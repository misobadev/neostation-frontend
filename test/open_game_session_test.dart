import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/services/game/game_session_manager.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/hakux_saf_save_service.dart';
import 'package:neostation/sync/i_sync_provider.dart';
import 'package:neostation/sync/open_game_guard.dart';
import 'package:neostation/sync/open_game_return.dart';

/// NEO-285: the guard learns which game each Android emulator may still have
/// open from the launch, and NeoStation coming back to the front syncs those
/// games' saves up, one sync per game at a time.

const _system = SystemModel(
  folderName: 'gba',
  realName: 'Game Boy Advance',
  iconImage: '',
  color: '#7E57C2',
);

// romPath stays null so ending the session touches no repository.
GameModel _game(String romname) => GameModel(
  romname: romname,
  realname: romname,
  name: romname,
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
  systemFolderName: 'gba',
  cloudSyncEnabled: true,
);

/// Counts after-close syncs; each waits for [gate] when it is set.
class _Sync implements ISyncProvider {
  final afterClose = <String>[];
  final events = <String>[];
  final rebaselined = <String>[];
  final markedBothChanged = <String>[];

  /// The record actions fail (a database error, a file changed meanwhile).
  bool actionsFail = false;

  /// Whether the provider knows whose records it would write (NeoSync: an
  /// account known), and that account's key.
  bool accountKnown = true;
  String? account;

  /// The accounts the check asked about, in order.
  final askedFor = <String?>[];

  @override
  Future<bool> canRecordLaunchDownloadsFor(String? account) async {
    askedFor.add(account);
    return accountKnown && (account == null || account == this.account);
  }

  Completer<void>? gate;

  @override
  String get providerId => 'fake';

  @override
  bool get isAuthenticated => true;

  final beforeLaunch = <({String romname, bool expired})>[];

  @override
  Future<SyncResult> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) async {
    beforeLaunch.add((
      romname: game.romname,
      expired: deadline?.isExpired ?? true,
    ));
    return SyncResult.ok();
  }

  @override
  Future<SyncResult> syncGameSavesAfterClose(GameModel game) async {
    afterClose.add(game.romname);
    events.add('start ${game.romname}');
    await gate?.future;
    await Future<void>.delayed(const Duration(milliseconds: 5));
    events.add('end ${game.romname}');
    return SyncResult.ok();
  }

  @override
  Future<bool> rebaselineIgnoredDownload(
    String path, {
    String? expectedHash,
  }) async {
    if (actionsFail) return false;
    rebaselined.add(path);
    return true;
  }

  @override
  Future<bool> markChangedOnBothSides(String path) async {
    if (actionsFail) return false;
    markedBothChanged.add(path);
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _HangingBeforeLaunchSync extends _Sync {
  _HangingBeforeLaunchSync(this.wait);

  final Future<void> wait;

  @override
  Future<SyncResult> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) async {
    beforeLaunch.add((
      romname: game.romname,
      expired: deadline?.isExpired ?? true,
    ));
    await wait;
    return SyncResult.ok();
  }
}

void main() {
  late OpenGameGuard guard;
  late OpenGameGuard previous;
  late DateTime clock;

  setUp(() {
    OpenGameReturn.resetForTesting();
    previous = OpenGameGuard.instance;
    // As main.dart wires it.
    clock = DateTime(2026, 11, 27, 12);
    guard = OpenGameGuard(
      recordsLaunches: true,
      runningGame: GameSessionManager.runningGame,
      now: () => clock,
    );
    OpenGameGuard.instance = guard;
  });

  tearDown(() {
    HakuXSafSaveService.resetForTesting();
    OpenGameGuard.instance = previous;
    OpenGameReturn.resetForTesting();
  });

  Future<void> launchAndEnd(
    GameModel game, {
    String? emulatorExeName,
    String? androidPackage,
  }) async {
    GameSessionManager.registerGameLaunch(
      _system,
      game,
      emulatorExeName: emulatorExeName,
      androidPackage: androidPackage,
      emulatorName: 'RetroArch',
    );
    expect(guard.mayBeOpen(game.romname, 'gba'), isTrue, reason: 'running');
    await GameSessionManager.endGameSession();
    await pumpEventQueue();
  }

  test('a launch with an Android emulator is recorded: the game may still '
      'be open after its session ends', () async {
    await launchAndEnd(
      _game('Game.gba'),
      androidPackage: 'com.retroarch.aarch64',
    );

    expect(guard.mayBeOpen('Game.gba', 'gba'), isTrue);
    expect(guard.openIn('Game.gba', 'gba'), 'RetroArch');
  });

  test('an Android app, or a launch with no package, is not', () async {
    await launchAndEnd(
      _game('App'),
      emulatorExeName: 'android_app',
      androidPackage: 'com.example.app',
    );
    await launchAndEnd(_game('Desktop.gba'));

    expect(guard.launches, isEmpty);
    expect(guard.mayBeOpen('App', 'gba'), isFalse);
    expect(guard.mayBeOpen('Desktop.gba', 'gba'), isFalse);
  });

  test('a desktop session being ended no longer counts as open, so the '
      'after-close sync it starts can pull', () async {
    final game = _game('Desktop.gba');
    bool? openDuringTeardown;
    // Runs on a desktop in the middle of ending the session, before its
    // state is cleared.
    GameSessionManager.setOnProcessExitCallback(
      () => openDuringTeardown = guard.mayBeOpen('Desktop.gba', 'gba'),
    );
    addTearDown(GameSessionManager.clearOnProcessExitCallback);

    await launchAndEnd(game);

    expect(openDuringTeardown, isFalse);
  });

  test("the return sync's game carries the launch's romname and system", () {
    const launch = OpenGameLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'UAT SaveTest.gb',
      systemFolder: 'gb',
      emulatorName: 'RetroArch',
      launchedAtMs: 0,
    );
    final game = OpenGameReturn.gameForLaunch(
      // As GameModel.fromDatabaseModel builds it: extension stripped; and
      // here from a row with no system folder (it copies the row's).
      GameModel(
        romname: 'UAT SaveTest',
        realname: 'UAT SaveTest',
        name: 'UAT SaveTest',
        year: '',
        developer: '',
        publisher: '',
        genre: '',
        players: '',
        rating: 0,
        cloudSyncEnabled: true,
      ),
      launch,
    );

    expect(game.romname, 'UAT SaveTest.gb');
    expect(game.systemFolderName, 'gb');
  });

  test('a game found in the list\'s form keeps it; one with a different '
      'stem keeps its own name', () {
    const launch = OpenGameLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game',
      systemFolder: 'gb',
      emulatorName: null,
      launchedAtMs: 0,
    );
    expect(
      OpenGameReturn.gameForLaunch(_game('Game.gb'), launch).romname,
      'Game.gb',
    );
    expect(
      OpenGameReturn.gameForLaunch(_game('Other'), launch).romname,
      'Other',
    );
  });

  test('the return sync gets the list\'s form of a game found without its '
      'extension, and is throttled by it', () async {
    var now = DateTime(2026, 11, 28, 12);
    OpenGameReturn.now = () => now;
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    final sync = _Sync();
    Future<void> comeBack() => OpenGameReturn.runReturnSync(
      guard: guard,
      provider: sync,
      // As a library row names it.
      findGame: (launch) async => _game('Game'),
    );

    await comeBack();
    expect(sync.afterClose, ['Game.gba']);

    now = now.add(const Duration(minutes: 1));
    await comeBack();
    expect(sync.afterClose, ['Game.gba'], reason: 'throttled');
  });

  test('a launch from the list waits for a return sync started under the '
      'name without the extension', () async {
    final sync = _Sync()..gate = Completer<void>();
    final returning = OpenGameReturn.syncGame(
      _game('Game'),
      sync,
      guard: guard,
    );
    final launching = OpenGameReturn.syncBeforeLaunch(
      _game('Game.gba'),
      sync,
      guard: guard,
    );
    await pumpEventQueue();
    expect(sync.beforeLaunch, isEmpty, reason: 'waiting for the return sync');

    sync.gate!.complete();
    await returning;
    await launching;
    expect(sync.beforeLaunch, hasLength(1));
  });

  test('two return syncs of one game never run at once', () async {
    final sync = _Sync()..gate = Completer<void>();
    final game = _game('Game.gba');

    final first = OpenGameReturn.syncGame(game, sync, guard: guard);
    final second = OpenGameReturn.syncGame(game, sync, guard: guard);
    await pumpEventQueue();
    sync.gate!.complete();
    await Future.wait([first, second]);

    expect(sync.afterClose, ['Game.gba']);

    await OpenGameReturn.syncGame(game, sync, guard: guard);
    expect(sync.afterClose, ['Game.gba', 'Game.gba'], reason: 'once done');
  });

  test(
    'coming back syncs every game that may still be open, one at a time',
    () async {
      await guard.recordLaunch(
        package: 'com.retroarch.aarch64',
        romname: 'First.gba',
        systemFolder: 'gba',
      );
      await guard.recordLaunch(
        package: 'it.dbtecno.pizzaboygba',
        romname: 'Second.gba',
        systemFolder: 'gba',
      );
      final sync = _Sync();

      await OpenGameReturn.runReturnSync(
        guard: guard,
        provider: sync,
        findGame: (launch) async => _game(launch.romname),
      );

      expect(sync.events, [
        'start First.gba',
        'end First.gba',
        'start Second.gba',
        'end Second.gba',
      ], reason: 'one game after the other, never overlapping');
    },
  );

  test('a game is synced at most once every two minutes when NeoStation '
      'comes back; the check of launch downloads runs every time', () async {
    var now = DateTime(2026, 11, 27, 12);
    OpenGameReturn.now = () => now;
    final dir = await Directory.systemTemp.createTemp('open_game_throttle_');
    addTearDown(() => dir.delete(recursive: true));
    final save = File('${dir.path}/Game.srm')..writeAsStringSync('B');
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    await guard.recordDownload(
      providerId: 'fake',
      romname: 'Game.gba',
      systemFolder: 'gba',
      path: save.path,
      beforeHash: md5.convert('A'.codeUnits).toString(),
      downloadedHash: md5.convert('B'.codeUnits).toString(),
    );
    final sync = _Sync();
    Future<void> comeBack() => OpenGameReturn.runReturnSync(
      guard: guard,
      provider: sync,
      findGame: (launch) async => _game(launch.romname),
      providerFor: (_) => sync,
    );

    await comeBack();
    expect(sync.afterClose, ['Game.gba']);

    // A minute later the emulator has written its old save back.
    now = now.add(const Duration(minutes: 1));
    save.writeAsStringSync('A');
    await comeBack();
    expect(sync.afterClose, ['Game.gba'], reason: 'not synced again yet');
    expect(sync.rebaselined, [save.path], reason: 'but checked');

    now = now.add(const Duration(minutes: 2));
    await comeBack();
    expect(sync.afterClose, ['Game.gba', 'Game.gba']);
  });

  group('every check looks at every launch download (NEO-285)', () {
    late Directory dir;
    String hashOf(String s) => md5.convert(s.codeUnits).toString();

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('open_game_checks_');
    });
    tearDown(() => dir.delete(recursive: true));

    test('a game the emulator switched away from: writing its old save back '
        'as it switches is caught, then the entry goes', () async {
      final save = File('${dir.path}/First.srm')..writeAsStringSync('B');
      await guard.recordLaunch(
        package: 'org.ppsspp.ppsspp',
        romname: 'First.iso',
        systemFolder: 'psp',
      );
      await guard.recordDownload(
        providerId: 'fake',
        romname: 'First.iso',
        systemFolder: 'psp',
        path: save.path,
        beforeHash: hashOf('A'),
        downloadedHash: hashOf('B'),
      );
      await guard.recordLaunch(
        package: 'org.ppsspp.ppsspp',
        romname: 'Second.iso',
        systemFolder: 'psp',
      );
      save.writeAsStringSync('A');
      final sync = _Sync();

      final ignored = await OpenGameReturn.checkLaunchDownloads(
        guard: guard,
        providerFor: (_) => sync,
      );

      expect(ignored, 1);
      expect(sync.rebaselined, [save.path]);
      expect(guard.downloads, isEmpty);
    });

    test('a closed game\'s save still holding the download is checked once '
        'more, then forgotten', () async {
      final save = File('${dir.path}/First.srm')..writeAsStringSync('B');
      await guard.recordLaunch(
        package: 'org.ppsspp.ppsspp',
        romname: 'First.iso',
        systemFolder: 'psp',
      );
      await guard.recordDownload(
        providerId: 'fake',
        romname: 'First.iso',
        systemFolder: 'psp',
        path: save.path,
        beforeHash: hashOf('A'),
        downloadedHash: hashOf('B'),
      );
      await OpenGameReturn.checkLaunchDownloads(guard: guard);
      expect(guard.downloads, hasLength(1), reason: 'still open: kept');

      await guard.recordLaunch(
        package: 'org.ppsspp.ppsspp',
        romname: 'Second.iso',
        systemFolder: 'psp',
      );
      await OpenGameReturn.checkLaunchDownloads(guard: guard);
      expect(guard.downloads, isEmpty);
    });

    test('a PS2 card downloaded at one game\'s launch is checked at another '
        'game\'s launch', () async {
      final card = File('${dir.path}/Mcd001.ps2')..writeAsStringSync('B');
      await guard.recordLaunch(
        package: 'xyz.aethersx2.android',
        romname: 'First.iso',
        systemFolder: 'ps2',
      );
      await guard.recordDownload(
        providerId: 'fake',
        romname: 'First.iso',
        systemFolder: 'ps2',
        path: card.path,
        beforeHash: hashOf('A'),
        downloadedHash: hashOf('B'),
      );
      card.writeAsStringSync('A');
      final sync = _Sync();

      // What the launch of the second game checks first.
      final ignored = await OpenGameReturn.checkLaunchDownloads(
        guard: guard,
        providerFor: (_) => sync,
      );

      expect(ignored, 1);
      expect(sync.rebaselined, [card.path]);
    });

    test('a save that can\'t be read keeps its entry while its game may be '
        'open, and for a day once it is closed (a memory card not mounted '
        'yet after a restart)', () async {
      await guard.recordLaunch(
        package: 'org.ppsspp.ppsspp',
        romname: 'First.iso',
        systemFolder: 'psp',
      );
      await guard.recordDownload(
        providerId: 'fake',
        romname: 'First.iso',
        systemFolder: 'psp',
        path: '${dir.path}/missing.srm',
        beforeHash: hashOf('A'),
        downloadedHash: hashOf('B'),
      );

      await OpenGameReturn.checkLaunchDownloads(guard: guard);
      expect(guard.downloads, hasLength(1), reason: 'its game may be open');

      await guard.recordLaunch(
        package: 'org.ppsspp.ppsspp',
        romname: 'Second.iso',
        systemFolder: 'psp',
      );
      clock = clock.add(const Duration(hours: 23));
      await OpenGameReturn.checkLaunchDownloads(guard: guard);
      expect(guard.downloads, hasLength(1), reason: 'closed, but kept a day');

      clock = clock.add(const Duration(hours: 2));
      await OpenGameReturn.checkLaunchDownloads(guard: guard);
      expect(guard.downloads, isEmpty, reason: 'closed for over a day');
    });
  });

  test('after a reboot each launch download gets one last check', () async {
    final dir = await Directory.systemTemp.createTemp('open_game_reboot_');
    addTearDown(() => dir.delete(recursive: true));
    String hashOf(String s) => md5.convert(s.codeUnits).toString();
    final store = _MemoryStore();
    var marker = 'count:1';
    OpenGameGuard booted() => OpenGameGuard(
      store: store,
      bootMarker: () async => marker,
      recordsLaunches: true,
    );
    final before = booted();
    await before.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    final writtenBack = File('${dir.path}/Game.srm')..writeAsStringSync('A');
    final stillDownloaded = File('${dir.path}/Game.state')
      ..writeAsStringSync('D');
    for (final (file, downloaded) in [
      (writtenBack, 'B'),
      (stillDownloaded, 'D'),
    ]) {
      await before.recordDownload(
        providerId: 'fake',
        romname: 'Game.gba',
        systemFolder: 'gba',
        path: file.path,
        beforeHash: hashOf('A'),
        downloadedHash: hashOf(downloaded),
      );
    }

    marker = 'count:2';
    final after = booted();
    await after.load();
    expect(after.mayBeOpen('Game.gba', 'gba'), isFalse);
    expect(after.downloads, hasLength(2));
    final sync = _Sync();

    final ignored = await OpenGameReturn.checkLaunchDownloads(
      guard: after,
      providerFor: (_) => sync,
    );

    expect(ignored, 1);
    expect(sync.rebaselined, [writtenBack.path]);
    expect(after.downloads, isEmpty, reason: 'checked once, then forgotten');
  });

  // NEO-320: NeoSync writes no record while no account is known (offline at
  // start-up, signed out). An old entry is then kept, for up to 30 days:
  // forgotten, the save the emulator wrote back would go up over the cloud's
  // newer copy at the next sync.
  for (final canRecord in [false, true]) {
    test(
      canRecord
          ? 'an old entry whose reset failed is forgotten once its game '
                "can't be open"
          : 'an old entry is kept while the provider can write no record',
      () async {
        final dir = await Directory.systemTemp.createTemp('open_game_old_');
        addTearDown(() => dir.delete(recursive: true));
        String hashOf(String s) => md5.convert(s.codeUnits).toString();
        final store = _MemoryStore();
        var marker = 'count:1';
        var now = DateTime(2026, 11, 27, 12);
        OpenGameGuard booted() => OpenGameGuard(
          store: store,
          bootMarker: () async => marker,
          recordsLaunches: true,
          now: () => now,
        );
        final before = booted();
        await before.recordLaunch(
          package: 'com.retroarch.aarch64',
          romname: 'Game.gba',
          systemFolder: 'gba',
        );
        final save = File('${dir.path}/Game.srm')..writeAsStringSync('A');
        await before.recordDownload(
          providerId: 'fake',
          romname: 'Game.gba',
          systemFolder: 'gba',
          path: save.path,
          beforeHash: hashOf('A'),
          downloadedHash: hashOf('B'),
        );
        // Restarted two days later: the game can't be open.
        marker = 'count:2';
        now = now.add(const Duration(days: 2));
        final after = booted();
        await after.load();
        expect(after.mayBeOpen('Game.gba', 'gba'), isFalse);
        final sync = _Sync()
          ..actionsFail = true
          ..accountKnown = canRecord;

        await OpenGameReturn.checkLaunchDownloads(
          guard: after,
          providerFor: (_) => sync,
        );

        expect(after.downloads, canRecord ? isEmpty : hasLength(1));
      },
    );
  }

  // NEO-320: a NeoSync entry carries the account it was downloaded under,
  // and is acted on only under that account: under another, the reset would
  // write the other account's record, and its cloud copy would later be
  // downloaded over the progress the save holds.
  group("a launch download's account", () {
    late Directory dir;
    String hashOf(String s) => md5.convert(s.codeUnits).toString();
    const accountA = 'neosync-user:a';
    const accountB = 'neosync-user:b';

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('open_game_account_');
    });
    tearDown(() => dir.delete(recursive: true));

    /// A save the emulator wrote back over a download recorded under
    /// [account], with its game still open.
    Future<File> writtenBack({
      String? account,
      bool unsyncedHere = false,
    }) async {
      final save = File('${dir.path}/Game.srm')..writeAsStringSync('A');
      await guard.recordLaunch(
        package: 'com.retroarch.aarch64',
        romname: 'Game.gba',
        systemFolder: 'gba',
      );
      await guard.recordDownload(
        providerId: 'fake',
        romname: 'Game.gba',
        systemFolder: 'gba',
        path: save.path,
        beforeHash: hashOf('A'),
        downloadedHash: hashOf('B'),
        unsyncedHere: unsyncedHere,
        account: account,
      );
      return save;
    }

    for (final unsyncedHere in [false, true]) {
      test('is not acted on under another account (kept), and is when its '
          'own is back${unsyncedHere ? ' (changes made here)' : ''}', () async {
        final save = await writtenBack(
          account: accountA,
          unsyncedHere: unsyncedHere,
        );
        final sync = _Sync()..account = accountB;
        List<String> acted() =>
            unsyncedHere ? sync.markedBothChanged : sync.rebaselined;

        expect(
          await OpenGameReturn.checkLaunchDownloads(
            guard: guard,
            providerFor: (_) => sync,
          ),
          0,
        );
        expect(acted(), isEmpty, reason: "not under B's record");
        expect(guard.downloads.single.account, accountA);
        expect(sync.askedFor, [accountA]);

        sync.account = accountA;
        await OpenGameReturn.checkLaunchDownloads(
          guard: guard,
          providerFor: (_) => sync,
        );
        expect(acted(), [save.path]);
        expect(guard.downloads, isEmpty);
      });
    }

    test('an entry with no account (kept before entries had one) is acted '
        'on under any account', () async {
      final save = await writtenBack();
      expect(guard.downloads.single.account, isNull);
      final sync = _Sync()..account = accountB;

      await OpenGameReturn.checkLaunchDownloads(
        guard: guard,
        providerFor: (_) => sync,
      );

      expect(sync.rebaselined, [save.path]);
      expect(guard.downloads, isEmpty);
    });

    test('an entry waiting for its account is kept while its game may be '
        "open, and for 30 days once it can't be", () async {
      await writtenBack(account: accountA);
      final sync = _Sync()..account = accountB;
      Future<void> check() => OpenGameReturn.checkLaunchDownloads(
        guard: guard,
        providerFor: (_) => sync,
      );

      // Still open after more than 30 days: kept.
      clock = clock.add(const Duration(days: 31));
      await check();
      expect(guard.downloads, hasLength(1), reason: 'its game may be open');

      // Closed now: over 30 days since it was recorded, so forgotten.
      await guard.recordLaunch(
        package: 'com.retroarch.aarch64',
        romname: 'Other.gba',
        systemFolder: 'gba',
      );
      await check();
      expect(guard.downloads, isEmpty);
      expect(sync.rebaselined, isEmpty);
    });

    test('an entry waiting for its account after a restart is kept at two '
        'days and at 29, and forgotten after 30', () async {
      final store = _MemoryStore();
      var marker = 'count:1';
      OpenGameGuard booted() => OpenGameGuard(
        store: store,
        bootMarker: () async => marker,
        recordsLaunches: true,
        now: () => clock,
      );
      final before = booted();
      await before.recordLaunch(
        package: 'com.retroarch.aarch64',
        romname: 'Game.gba',
        systemFolder: 'gba',
      );
      final save = File('${dir.path}/Game.srm')..writeAsStringSync('A');
      await before.recordDownload(
        providerId: 'fake',
        romname: 'Game.gba',
        systemFolder: 'gba',
        path: save.path,
        beforeHash: hashOf('A'),
        downloadedHash: hashOf('B'),
        account: accountA,
      );
      marker = 'count:2';
      final after = booted();
      await after.load();
      expect(after.mayBeOpen('Game.gba', 'gba'), isFalse);
      final sync = _Sync()..account = accountB;
      Future<void> check() => OpenGameReturn.checkLaunchDownloads(
        guard: after,
        providerFor: (_) => sync,
      );

      clock = clock.add(const Duration(days: 2));
      await check();
      expect(after.downloads, hasLength(1), reason: 'two days: kept');

      clock = clock.add(const Duration(days: 27));
      await check();
      expect(after.downloads, hasLength(1), reason: '29 days: kept');

      clock = clock.add(const Duration(days: 1, minutes: 1));
      await check();
      expect(after.downloads, isEmpty, reason: 'over 30 days: forgotten');
      expect(sync.rebaselined, isEmpty);
    });

    test(
      'a failed action under its own account follows the one-day rule',
      () async {
        final store = _MemoryStore();
        var marker = 'count:1';
        OpenGameGuard booted() => OpenGameGuard(
          store: store,
          bootMarker: () async => marker,
          recordsLaunches: true,
          now: () => clock,
        );
        final before = booted();
        await before.recordLaunch(
          package: 'com.retroarch.aarch64',
          romname: 'Game.gba',
          systemFolder: 'gba',
        );
        final save = File('${dir.path}/Game.srm')..writeAsStringSync('A');
        await before.recordDownload(
          providerId: 'fake',
          romname: 'Game.gba',
          systemFolder: 'gba',
          path: save.path,
          beforeHash: hashOf('A'),
          downloadedHash: hashOf('B'),
          account: accountA,
        );
        marker = 'count:2';
        final after = booted();
        await after.load();
        final sync = _Sync()
          ..account = accountA
          ..actionsFail = true;
        Future<void> check() => OpenGameReturn.checkLaunchDownloads(
          guard: after,
          providerFor: (_) => sync,
        );

        clock = clock.add(const Duration(hours: 23));
        await check();
        expect(after.downloads, hasLength(1), reason: 'under a day: kept');

        clock = clock.add(const Duration(hours: 2));
        await check();
        expect(after.downloads, isEmpty, reason: 'over a day: forgotten');
      },
    );

    group('kept in the store', () {
      Map<String, Object?> oldEntry(String path) => {
        'provider': 'fake',
        'romname': 'Game.gba',
        'system': 'gba',
        'path': path,
        'before': hashOf('A'),
        'downloaded': hashOf('B'),
        'game': null,
        'unsynced': false,
        'at': clock.millisecondsSinceEpoch,
      };

      test(
        'an entry kept before entries had an account loads with none',
        () async {
          final store = _MemoryStore()
            ..value = jsonEncode({
              'boot': 'count:1',
              'launches': [],
              'downloads': [oldEntry('${dir.path}/Game.srm')],
            });
          final loaded = OpenGameGuard(
            store: store,
            bootMarker: () async => 'count:1',
            recordsLaunches: true,
            now: () => clock,
          );
          await loaded.load();

          expect(loaded.downloads.single.account, isNull);
        },
      );

      test('an entry keeps its account across a restart', () async {
        final store = _MemoryStore();
        OpenGameGuard booted() => OpenGameGuard(
          store: store,
          bootMarker: () async => 'count:1',
          recordsLaunches: true,
          now: () => clock,
        );
        await booted().recordDownload(
          providerId: 'fake',
          romname: 'Game.gba',
          systemFolder: 'gba',
          path: '${dir.path}/Game.srm',
          beforeHash: hashOf('A'),
          downloadedHash: hashOf('B'),
          account: accountA,
        );
        final saved = jsonDecode(store.value!) as Map;
        expect((saved['downloads'] as List).single['account'], accountA);

        final loaded = booted();
        await loaded.load();
        expect(loaded.downloads.single.account, accountA);
      });

      test("an account that isn't a string reads as none", () {
        expect(
          LaunchDownload.fromJson({
            ...oldEntry('/saves/Game.srm'),
            'account': 42,
          })?.account,
          isNull,
        );
      });
    });
  });

  test('a reset that doesn\'t take keeps the entry for the next check and '
      'rings no bell', () async {
    final dir = await Directory.systemTemp.createTemp('open_game_fail_');
    addTearDown(() => dir.delete(recursive: true));
    String hashOf(String s) => md5.convert(s.codeUnits).toString();
    final save = File('${dir.path}/Game.srm')..writeAsStringSync('A');
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    await guard.recordDownload(
      providerId: 'fake',
      romname: 'Game.gba',
      systemFolder: 'gba',
      path: save.path,
      beforeHash: hashOf('A'),
      downloadedHash: hashOf('B'),
    );
    final sync = _Sync()..actionsFail = true;
    final bell = GlobalNotificationService()..dismiss();
    addTearDown(bell.dismiss);

    final ignored = await OpenGameReturn.checkLaunchDownloads(
      guard: guard,
      providerFor: (_) => sync,
    );

    expect(ignored, 0);
    expect(guard.downloads, hasLength(1));
    expect(
      bell.notifier.value.where((n) => n.id.startsWith('open-game-')),
      isEmpty,
    );

    // With no provider to ask, the same.
    await OpenGameReturn.checkLaunchDownloads(
      guard: guard,
      providerFor: (_) => null,
    );
    expect(guard.downloads, hasLength(1));

    sync.actionsFail = false;
    expect(
      await OpenGameReturn.checkLaunchDownloads(
        guard: guard,
        providerFor: (_) => sync,
      ),
      1,
    );
    expect(guard.downloads, isEmpty);
  });

  test('a save with changes made here whose both-sides mark doesn\'t take '
      'keeps its entry for the next check', () async {
    final dir = await Directory.systemTemp.createTemp('open_game_mark_fail_');
    addTearDown(() => dir.delete(recursive: true));
    String hashOf(String s) => md5.convert(s.codeUnits).toString();
    final save = File('${dir.path}/Game.srm')..writeAsStringSync('A');
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    await guard.recordDownload(
      providerId: 'fake',
      romname: 'Game.gba',
      systemFolder: 'gba',
      path: save.path,
      beforeHash: hashOf('A'),
      downloadedHash: hashOf('B'),
      unsyncedHere: true,
    );
    final sync = _Sync()..actionsFail = true;

    await OpenGameReturn.checkLaunchDownloads(
      guard: guard,
      providerFor: (_) => sync,
    );
    expect(guard.downloads, hasLength(1));
    expect(sync.markedBothChanged, isEmpty);

    sync.actionsFail = false;
    await OpenGameReturn.checkLaunchDownloads(
      guard: guard,
      providerFor: (_) => sync,
    );
    expect(sync.markedBothChanged, [save.path]);
    expect(guard.downloads, isEmpty);
  });

  test('concurrent checks share one; a later one checks afresh', () async {
    final first = OpenGameReturn.checkLaunchDownloads(guard: guard);
    final second = OpenGameReturn.checkLaunchDownloads(guard: guard);
    expect(identical(first, second), isTrue);
    await first;

    final third = OpenGameReturn.checkLaunchDownloads(guard: guard);
    expect(identical(third, first), isFalse);
    await third;
  });

  test('a check forgets only the entry it checked, not another provider\'s '
      'for the same save', () async {
    final dir = await Directory.systemTemp.createTemp('open_game_two_');
    addTearDown(() => dir.delete(recursive: true));
    String hashOf(String s) => md5.convert(s.codeUnits).toString();
    final save = File('${dir.path}/Game.srm')..writeAsStringSync('B');
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    // RomM's download is what the save holds: kept while the game is open.
    await guard.recordDownload(
      providerId: 'romm',
      romname: 'Game.gba',
      systemFolder: 'gba',
      path: save.path,
      beforeHash: hashOf('A'),
      downloadedHash: hashOf('B'),
    );
    // NeoSync's: the save has changed since, so it is checked off.
    await guard.recordDownload(
      providerId: 'neosync',
      romname: 'Game.gba',
      systemFolder: 'gba',
      path: save.path,
      beforeHash: hashOf('X'),
      downloadedHash: hashOf('Y'),
    );

    await OpenGameReturn.checkLaunchDownloads(guard: guard);

    expect(guard.downloads.map((d) => d.providerId), ['romm']);
  });

  test('a return sync started meanwhile by a launch is left to it', () async {
    await guard.recordLaunch(
      package: 'com.retroarch.aarch64',
      romname: 'Game.gba',
      systemFolder: 'gba',
    );
    final sync = _Sync();
    addTearDown(GameSessionManager.clearLaunchPending);

    await OpenGameReturn.runReturnSync(
      guard: guard,
      provider: sync,
      findGame: (launch) async {
        // The user launches a game while the game is being looked up.
        GameSessionManager.beginLaunchPending();
        return _game(launch.romname);
      },
    );

    expect(sync.afterClose, isEmpty);
  });

  test('a launch whose return sync is still running when the wait ends '
      'syncs nothing, so the two never sync the game at once', () async {
    final sync = _Sync()..gate = Completer<void>();
    final game = _game('Game.gba');
    final returning = OpenGameReturn.syncGame(game, sync, guard: guard);

    final result = await OpenGameReturn.syncBeforeLaunch(
      game,
      sync,
      guard: guard,
      returnSyncWait: const Duration(milliseconds: 50),
      budget: const Duration(seconds: 5),
    );

    expect(result.success, isTrue, reason: 'the launch goes ahead');
    expect(sync.beforeLaunch, isEmpty);
    sync.gate!.complete();
    await returning;
  });

  test('a launch whose return sync ends within the wait gets its whole '
      'budget after it', () async {
    final sync = _Sync()..gate = Completer<void>();
    final game = _game('Game.gba');
    final returning = OpenGameReturn.syncGame(game, sync, guard: guard);
    Timer(const Duration(milliseconds: 80), sync.gate!.complete);

    await OpenGameReturn.syncBeforeLaunch(
      game,
      sync,
      guard: guard,
      returnSyncWait: const Duration(milliseconds: 200),
      // Shorter than the wait already spent: it starts after it.
      budget: const Duration(milliseconds: 50),
    );

    expect(sync.beforeLaunch, [(romname: 'Game.gba', expired: false)]);
    await returning;
  });

  test('a launch of a game that doesn\'t name its system waits for its '
      'return sync, found by the system the launch knows', () async {
    final sync = _Sync()..gate = Completer<void>();
    // The session's end names the system (from the session's).
    final returning = OpenGameReturn.syncGame(
      _game('Game.gba'),
      sync,
      guard: guard,
    );
    final noSystem = GameModel(
      romname: 'Game.gba',
      realname: 'Game.gba',
      name: 'Game.gba',
      year: '',
      developer: '',
      publisher: '',
      genre: '',
      players: '',
      rating: 0,
      cloudSyncEnabled: true,
    );
    final launching = OpenGameReturn.syncBeforeLaunch(
      noSystem,
      sync,
      systemFolder: 'gba',
      guard: guard,
    );
    await pumpEventQueue();
    expect(sync.beforeLaunch, isEmpty, reason: 'waiting for the return sync');

    sync.gate!.complete();
    await returning;
    await launching;
    expect(sync.beforeLaunch, hasLength(1));
  });

  test('a launch waits for the return sync of its game when it ends in '
      'time', () async {
    final sync = _Sync()..gate = Completer<void>();
    final game = _game('Game.gba');
    final returning = OpenGameReturn.syncGame(game, sync, guard: guard);
    final launching = OpenGameReturn.syncBeforeLaunch(game, sync, guard: guard);
    await pumpEventQueue();
    expect(sync.beforeLaunch, isEmpty, reason: 'still waiting');

    sync.gate!.complete();
    await returning;
    await launching;
    expect(sync.beforeLaunch, hasLength(1));
  });

  group('hakuX SAF lifecycle', () {
    GameModel xboxGame() =>
        _game('NHL 07 (USA).iso').copyWith(systemFolderName: 'xbox');

    HakuXSafPreparation prepared(GameModel game) => HakuXSafPreparation(
      game: game,
      configured: true,
      ready: true,
      emulatorUniqueId: HakuXSafSaveService.emulatorUniqueId,
    );

    test('refreshes before sync and flushes afterwards', () async {
      final events = <String>[];
      final sync = _Sync();
      HakuXSafSaveService.overrideForTesting(
        prepare: (game, {emulatorId, required timeout}) async {
          events.add('refresh');
          return prepared(game);
        },
        flush: (preparation, {required timeout}) async {
          events.add('flush');
          return true;
        },
      );

      final result = await OpenGameReturn.syncBeforeLaunch(
        xboxGame(),
        sync,
        emulatorId: HakuXSafSaveService.emulatorUniqueId,
        guard: guard,
      );

      expect(result.success, isTrue);
      expect(sync.beforeLaunch, hasLength(1));
      expect(events, ['refresh', 'flush']);
    });

    test(
      'does not use another Xbox custom folder when SAF is not configured',
      () async {
        final sync = _Sync();
        HakuXSafSaveService.overrideForTesting(
          prepare: (game, {emulatorId, required timeout}) async =>
              HakuXSafPreparation(
                game: game,
                configured: false,
                ready: true,
                emulatorUniqueId: emulatorId,
              ),
        );

        final result = await OpenGameReturn.syncBeforeLaunch(
          xboxGame(),
          sync,
          emulatorId: HakuXSafSaveService.emulatorUniqueId,
          guard: guard,
        );

        expect(result.success, isTrue);
        expect(sync.beforeLaunch, isEmpty);
      },
    );

    test('busy SAF access blocks launch', () async {
      final sync = _Sync();
      HakuXSafSaveService.overrideForTesting(
        prepare: (game, {emulatorId, required timeout}) async =>
            HakuXSafPreparation(
              game: game,
              configured: true,
              ready: false,
              emulatorUniqueId: emulatorId,
            ),
      );

      final result = await OpenGameReturn.syncBeforeLaunch(
        xboxGame(),
        sync,
        emulatorId: HakuXSafSaveService.emulatorUniqueId,
        guard: guard,
      );

      expect(result.data, HakuXSafSaveService.launchBlockingFailure);
      expect(sync.beforeLaunch, isEmpty);
    });

    test('an incomplete provider flush blocks launch', () async {
      final sync = _Sync();
      HakuXSafSaveService.overrideForTesting(
        prepare: (game, {emulatorId, required timeout}) async => prepared(game),
        flush: (preparation, {required timeout}) async => false,
      );

      final result = await OpenGameReturn.syncBeforeLaunch(
        xboxGame(),
        sync,
        emulatorId: HakuXSafSaveService.emulatorUniqueId,
        guard: guard,
      );

      expect(result.data, HakuXSafSaveService.launchBlockingFailure);
      expect(sync.beforeLaunch, hasLength(1));
    });

    test(
      'a hakuX sync that exceeds its budget blocks instead of continuing',
      () async {
        final never = Completer<void>();
        final sync = _HangingBeforeLaunchSync(never.future);
        var flushed = false;
        HakuXSafSaveService.overrideForTesting(
          prepare: (game, {emulatorId, required timeout}) async =>
              prepared(game),
          flush: (preparation, {required timeout}) async {
            flushed = true;
            return true;
          },
        );

        final result = await OpenGameReturn.syncBeforeLaunch(
          xboxGame(),
          sync,
          emulatorId: HakuXSafSaveService.emulatorUniqueId,
          guard: guard,
          budget: const Duration(milliseconds: 20),
        );

        expect(result.data, HakuXSafSaveService.launchBlockingFailure);
        expect(flushed, isFalse);
      },
    );

    test(
      'serializes different games that share the same hakuX provider',
      () async {
        final firstPrepared = Completer<void>();
        var preparations = 0;
        final sync = _Sync();
        HakuXSafSaveService.overrideForTesting(
          prepare: (game, {emulatorId, required timeout}) async {
            preparations++;
            if (preparations == 1) await firstPrepared.future;
            return prepared(game);
          },
          flush: (preparation, {required timeout}) async => true,
        );

        final first = OpenGameReturn.syncBeforeLaunch(
          xboxGame(),
          sync,
          emulatorId: HakuXSafSaveService.emulatorUniqueId,
          guard: guard,
        );
        final second = OpenGameReturn.syncBeforeLaunch(
          xboxGame().copyWith(romname: 'Halo.iso'),
          sync,
          emulatorId: HakuXSafSaveService.emulatorUniqueId,
          guard: guard,
        );
        await pumpEventQueue();

        expect(preparations, 1);

        firstPrepared.complete();
        await Future.wait([first, second]);
        expect(preparations, 2);
      },
    );
  });

  // NeoStation #892 review (C7): the launch was recorded after the emulator
  // started, unawaited, so Android stopping NeoStation right then lost it.
  group('an Android launch', () {
    test('is recorded before the emulator starts', () async {
      var openWhenStarting = false;
      final result = await GameSessionManager.startAndroidEmulator(
        _system,
        _game('Game.gba'),
        package: 'com.retroarch.aarch64',
        emulatorName: 'RetroArch',
        start: () async {
          openWhenStarting = guard.mayBeOpen('Game.gba', _system.folderName);
          return true;
        },
      );
      expect(result, isTrue);
      expect(openWhenStarting, isTrue);
      expect(guard.mayBeOpen('Game.gba', _system.folderName), isTrue);
    });

    test('that fails puts back the game the emulator had open', () async {
      await guard.recordLaunch(
        package: 'com.retroarch.aarch64',
        romname: 'Before.gba',
        systemFolder: _system.folderName,
      );
      for (final start in <Future<Object?> Function()>[
        () async => false,
        () async => throw Exception('no activity'),
      ]) {
        try {
          await GameSessionManager.startAndroidEmulator(
            _system,
            _game('Game.gba'),
            package: 'com.retroarch.aarch64',
            emulatorName: 'RetroArch',
            start: start,
          );
        } catch (_) {}
        expect(guard.mayBeOpen('Before.gba', _system.folderName), isTrue);
        expect(guard.mayBeOpen('Game.gba', _system.folderName), isFalse);
      }
    });

    test(
      'that fails in an emulator with nothing open records nothing',
      () async {
        await GameSessionManager.startAndroidEmulator(
          _system,
          _game('Game.gba'),
          package: 'com.retroarch.aarch64',
          emulatorName: 'RetroArch',
          start: () async => false,
        );
        expect(guard.mayBeOpen('Game.gba', _system.folderName), isFalse);
      },
    );
  });
}

class _MemoryStore implements OpenGameStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String value) async => this.value = value;
}
