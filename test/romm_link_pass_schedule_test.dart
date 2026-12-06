import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/romm_link_row.dart';
import 'package:neostation/models/romm_platform.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/romm_rom_page.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm/romm_library_linker.dart';
import 'package:neostation/services/romm/romm_link_runner.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/sync/sync_manager.dart';
import 'package:neostation/utils/romm_failure_message.dart';

import 'database_test_helper.dart';

/// How [RomMSyncProvider] schedules the connect-time link pass: after a
/// disconnected → connected transition it runs before the pending-upload
/// sweep, under that sweep's guards, never overlapping itself, and
/// invalidates the linked games' cached state once per run rather than once
/// per game.
///
/// The linker itself is a recording fake — its algorithm has its own tests —
/// so the linker is faked here, but the real platform loader classifies against app_systems, so a test database is seeded.

/// The Tools run's text, in English, with the failure messages it may need.
final _linkStrings = RommLinkStrings(
  title: 'Link library to RomM',
  preparing: 'Preparing…',
  progressTemplate: '{done} of {total} — {system}',
  doneTemplate: 'Linked {count} games',
  nothingToDo: 'Nothing new to link',
  failed: 'Linking failed',
  unavailable: 'Not available right now',
  stoppedEarlyTemplate: 'Stopped early — linked {count} games so far',
  partialTemplate: 'Linked {count} games; {failed} systems unread',
  failureTexts: {
    for (final key in rommBrowseFailureKeys) key: AppLocale.en[key] as String,
  },
);

class _FakeRommService extends RommService {
  /// What [getPlatforms] answers — after [platformsGate] completes, when one
  /// is set, so a test can hold a platform load open — or [platformsError],
  /// thrown instead when set.
  List<RommPlatform> platforms = const [];
  Completer<void>? platformsGate;
  Object? platformsError;

  /// How many times the platform list was asked for.
  int platformRequests = 0;

  @override
  bool get playtimeSyncAvailable => false;

  @override
  Future<List<RommPlatform>> getPlatforms() async {
    platformRequests++;
    final gate = platformsGate;
    if (gate != null) await gate.future;
    final error = platformsError;
    if (error != null) throw error;
    return platforms;
  }
}

class _FakeBrowse extends RommProvider {
  final RommService fakeService;
  bool connected = false;
  int cacheInvalidations = 0;

  /// Reports "loading" with nothing in flight and an empty list, the state
  /// left behind when a forced reload starts under the pass.
  bool stuckLoading = false;

  _FakeBrowse(this.fakeService);

  @override
  bool get isConnected => connected;

  @override
  RommService get service => fakeService;

  @override
  bool get isLoadingPlatforms => stuckLoading || super.isLoadingPlatforms;

  @override
  Future<void> loadPlatforms({bool force = false}) {
    if (stuckLoading) return Future.value();
    return super.loadPlatforms(force: force);
  }

  @override
  void invalidateDownloadedCache() => cacheInvalidations++;

  void goOnline() {
    connected = true;
    notifyListeners();
  }

  void goOffline() {
    connected = false;
    notifyListeners();
  }
}

/// Records each run, optionally holding it open until [release] is called.
class _FakeLinker extends RommLibraryLinker {
  final List<String> events;
  RommLinkPassSummary result = const RommLinkPassSummary();
  Completer<void>? _gate;
  int runs = 0;

  _FakeLinker(this.events)
    : super(
        listPlatforms: () async => const [],
        resolveSystem: (_) async => null,
        fetchPage: ({required platformId, required limit, required offset}) =>
            throw UnimplementedError(),
        listGames: () async => const [],
        loadRomIdIndex: () async => const RommRomIdIndex({}),
        putMappingsIfAbsent: (_) async => (inserted: 0, failed: false),
      );

  void hold() => _gate = Completer<void>();
  void release() => _gate?.complete();

  @override
  Future<RommLinkPassSummary> run({
    void Function(int done, int total, String system)? onProgress,
  }) async {
    runs++;
    events.add('link');
    final gate = _gate;
    if (gate != null) await gate.future;
    return result;
  }
}

/// The provider with the sweep replaced by a recorder, so the order of the
/// connect-time work can be asserted without any saves on disk.
class _RecordingProvider extends RomMSyncProvider {
  final List<String> events;

  _RecordingProvider(
    super.browse,
    super.neoSync, {
    required this.events,
    required super.linker,
    super.autoSweep,
  }) : super(sweepStartupDelay: Duration.zero);

  bool disposed = false;

  @override
  void dispose() {
    if (disposed) return;
    disposed = true;
    super.dispose();
  }

  @override
  Future<SyncResult> retryPendingUploads() async {
    events.add('sweep');
    return SyncResult.ok();
  }
}

const _snes = SystemModel(
  folderName: 'snes',
  realName: 'SNES',
  iconImage: '',
  color: '#000000',
  folders: ['snes'],
);

void main() {
  // The real platform load classifies platforms against the systems table,
  // so the tests that let it run need a database — an empty one will do.
  final helper = DatabaseTestHelper();
  late _FakeBrowse browse;
  late List<String> events;
  late _FakeLinker linker;
  late _RecordingProvider provider;

  /// A real linker over in-memory fakes whose platform list comes from the
  /// provider's own lister — the seam under test. One unlinked local game,
  /// one server ROM named the same, so a run that sees the platform links it.
  RommLibraryLinker realLinker() => RommLibraryLinker(
    listPlatforms: () => provider.listPlatformsForLinkPass(),
    resolveSystem: (_) async => _snes,
    fetchPage: ({required platformId, required limit, required offset}) async =>
        RommRomPage(
          items: [
            RommRom(
              id: 10,
              name: 'Game',
              platformId: platformId,
              platformSlug: 'snes',
              fsName: 'Game.sfc',
              fsNameNoExt: 'Game',
              fsExtension: 'sfc',
            ),
          ],
          total: 1,
        ),
    listGames: () async => [
      rommLinkRow(filename: 'Game.sfc', systemFolder: 'snes'),
    ],
    loadRomIdIndex: () async => const RommRomIdIndex({}),
    putMappingsIfAbsent: (entries) async =>
        (inserted: entries.length, failed: false),
  );

  setUp(() async {
    await helper.setUp();
    browse = _FakeBrowse(_FakeRommService());
    events = [];
    linker = _FakeLinker(events);
    LoggerService.instance.startCapture();
  });

  tearDown(() async {
    LoggerService.instance.takeCapture();
    SyncManager.instance.unregister(RomMSyncProvider.kProviderId);
    provider.dispose();
    await helper.tearDown();
  });

  /// Builds the provider and makes RomM the active save provider, so the
  /// sweep half of the connect-time work is not gated off.
  Future<void> build({
    bool autoSweep = true,
    RommLibraryLinker? withLinker,
  }) async {
    provider = _RecordingProvider(
      browse,
      NeoSyncProvider(NeoSyncService()),
      events: events,
      linker: withLinker ?? linker,
      autoSweep: autoSweep,
    );
    SyncManager.instance.register(provider);
    await SyncManager.instance.setActive(
      RomMSyncProvider.kProviderId,
      persist: (_) async {},
    );
  }

  group('linkLibrary', () {
    test('the linked games are invalidated once, not per game', () async {
      await build(autoSweep: false);
      browse.connected = true;
      linker.result = const RommLinkPassSummary(
        rowsAdded: 3,
        linkedRomnames: ['A', 'B', 'C'],
      );
      var notifications = 0;
      provider.addListener(() => notifications++);

      final summary = await provider.linkLibrary();

      expect(summary?.rowsAdded, 3);
      expect(browse.cacheInvalidations, 1);
      expect(notifications, 0, reason: 'nothing was cached for these games');
    });

    test('a pass that linked nothing invalidates nothing', () async {
      await build(autoSweep: false);
      browse.connected = true;

      await provider.linkLibrary();

      expect(browse.cacheInvalidations, 0);
    });

    test('a second call while one is in flight is skipped', () async {
      await build(autoSweep: false);
      browse.connected = true;
      linker.hold();

      final first = provider.linkLibrary();
      final second = await provider.linkLibrary();

      expect(second, isNull);
      expect(linker.runs, 1);
      linker.release();
      expect(await first, isNotNull);
      expect(
        LoggerService.instance.takeCapture(),
        contains('i|RomM link pass skipped: a pass is already running'),
      );
    });

    test('a bulk ROM sync in progress is refused with a reason', () async {
      await build(autoSweep: false);
      browse.connected = true;
      final firstPage = Completer<RommRomPage>();
      final sync = browse.bulkSync.run(
        sourceLabel: 'SNES',
        fetchPage: ({required limit, required offset}) => firstPage.future,
        isDownloaded: (_) async => false,
        download: (_) async => throw UnimplementedError(),
      );

      expect(await provider.linkLibrary(), isNull);
      expect(linker.runs, 0);

      firstPage.complete(const RommRomPage(items: []));
      await sync;
    });

    test('disconnected: skipped', () async {
      await build(autoSweep: false);

      expect(await provider.linkLibrary(), isNull);
      expect(linker.runs, 0);
    });

    test('a platform load in flight is awaited, not raced', () async {
      final svc = browse.fakeService as _FakeRommService;
      svc.platforms = [
        const RommPlatform(id: 1, name: 'SNES', slug: 'snes', romCount: 1),
      ];
      svc.platformsGate = Completer<void>();
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;

      // The browse screen's load, still waiting on the server.
      final load = browse.loadPlatforms();
      expect(browse.isLoadingPlatforms, isTrue);

      final pass = provider.linkLibrary();
      await pumpEventQueue();
      expect(
        LoggerService.instance.takeCapture(),
        contains(
          'i|RomM link pass waiting: the platform list is still loading',
        ),
      );

      svc.platformsGate!.complete();
      await load;
      final summary = await pass;

      expect(summary, isNotNull);
      expect(summary!.platformsProcessed, 1);
      expect(summary.rowsAdded, 1, reason: 'the pass saw the loaded list');
    });

    test(
      'a list still loading fails the pass by name rather than skipping it',
      () async {
        await build(autoSweep: false, withLinker: realLinker());
        browse.connected = true;
        browse.stuckLoading = true;

        // Propagates rather than returning null. A null is reserved for the
        // three guards, which the runner reports as "unavailable"; flattening a
        // failed platform read into one told the user the pass had been skipped
        // when the server had actually errored.
        await expectLater(
          provider.linkLibrary(),
          throwsA(
            isA<RommLinkPassException>().having(
              (e) => e.toString(),
              'toString',
              'RomM link pass failed: platform enumeration failed: '
                  'Bad state: the platform list is still loading',
            ),
          ),
        );
      },
    );

    // The failure itself, not its English message, so the Tools row can say
    // why in the app language.
    test('a platform list that failed to load fails the pass with its '
        'failure', () async {
      (browse.fakeService as _FakeRommService).platformsError = RommException(
        'Request failed (500)',
        statusCode: 500,
        kind: RommFailure.serverError,
      );
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;

      await expectLater(
        provider.linkLibrary(),
        throwsA(
          isA<RommLinkPassException>().having(
            (e) => e.cause,
            'cause',
            isA<RommException>()
                .having((c) => c.kind, 'kind', RommFailure.serverError)
                .having((c) => c.statusCode, 'statusCode', 500),
          ),
        ),
      );
    });

    test('the Tools run says why the platform list failed to load', () async {
      (browse.fakeService as _FakeRommService).platformsError = RommException(
        'Cannot reach server',
        kind: RommFailure.unreachable,
        detail: 'Connection refused',
      );
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;
      GlobalNotificationService().notifier.value = [];
      addTearDown(() => GlobalNotificationService().notifier.value = []);

      final linked = await RommLinkRunner.run(strings: _linkStrings);

      expect(linked, isNull);
      final row = GlobalNotificationService().notifier.value.firstWhere(
        (n) => n.id == RommLinkRunner.notificationId,
      );
      expect(row.message, "Can't reach the RomM server: Connection refused");
      expect(row.type, GlobalNotificationType.error);
    });

    // Only the platform load's own failure counts. Another RomM load (the RomM
    // tab opening loads the collections too) that failed while the platforms
    // were on their way left its error where the pass read it, so a server
    // with no platforms failed the pass with the collections' error instead
    // of reporting nothing to link.
    test('another load failing meanwhile doesn\'t fail an empty platform '
        'list', () async {
      final svc = browse.fakeService as _FakeRommService;
      svc.platformsGate = Completer<void>();
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;

      final listing = provider.listPlatformsForLinkPass();
      await pumpEventQueue();
      // The fake browse provider's own service is unconfigured, so this fails
      // ("Server URL is empty") without a request, as a server error would.
      await browse.loadCollections();
      expect(browse.collectionsFailure, isNotNull);
      expect(browse.lastError, isNotNull, reason: 'the error the pass read');

      svc.platformsGate!.complete();
      expect(await listing, isEmpty);
    });

    // The RomM tab (or an earlier run) leaves the platform list cached; the
    // run reloads it, so a server that has gone away fails the run with its
    // reason instead of failing platform by platform behind "nothing new".
    test('a cached platform list is reloaded for the run', () async {
      final svc = browse.fakeService as _FakeRommService;
      svc.platforms = [
        const RommPlatform(id: 1, name: 'SNES', slug: 'snes', romCount: 1),
      ];
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;
      await browse.loadPlatforms();
      expect(svc.platformRequests, 1);

      final summary = await provider.linkLibrary();

      expect(svc.platformRequests, 2);
      expect(summary!.rowsAdded, 1);
    });

    // A load can start just as the one the pass waited for finishes (from a
    // listener of its last notification), before the pass's forced reload;
    // the forced call then does nothing, and the pass must wait for that load
    // rather than read the list it is replacing.
    test('a load that starts as the awaited one ends is awaited too', () async {
      final svc = browse.fakeService as _FakeRommService;
      svc.platforms = [
        const RommPlatform(id: 1, name: 'SNES', slug: 'snes', romCount: 1),
      ];
      svc.platformsGate = Completer<void>();
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;

      final first = browse.loadPlatforms();
      final secondGate = Completer<void>();
      var started = false;
      void startSecond() {
        if (started || browse.isLoadingPlatforms) return;
        started = true;
        // Held open, so a pass that didn't wait would read the list first.
        svc.platformsGate = secondGate;
        svc.platformsError = RommException(
          'Request failed (500)',
          statusCode: 500,
          kind: RommFailure.serverError,
        );
        browse.loadPlatforms(force: true);
      }

      browse.addListener(startSecond);
      addTearDown(() => browse.removeListener(startSecond));

      final pass = provider.linkLibrary();
      svc.platformsGate!.complete();
      await first;
      await pumpEventQueue();
      secondGate.complete();

      await expectLater(
        pass,
        throwsA(
          isA<RommLinkPassException>().having(
            (e) => e.cause,
            'cause',
            isA<RommException>().having((c) => c.statusCode, 'status', 500),
          ),
        ),
      );
    });

    test('a cached platform list that fails to reload fails the run with '
        'its reason', () async {
      final svc = browse.fakeService as _FakeRommService;
      svc.platforms = [
        const RommPlatform(id: 1, name: 'SNES', slug: 'snes', romCount: 1),
      ];
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;
      await browse.loadPlatforms();
      svc.platformsError = RommException(
        'Cannot reach server',
        kind: RommFailure.unreachable,
        detail: 'Connection refused',
      );
      GlobalNotificationService().notifier.value = [];
      addTearDown(() => GlobalNotificationService().notifier.value = []);

      final linked = await RommLinkRunner.run(strings: _linkStrings);

      expect(linked, isNull);
      final row = GlobalNotificationService().notifier.value.firstWhere(
        (n) => n.id == RommLinkRunner.notificationId,
      );
      expect(row.message, "Can't reach the RomM server: Connection refused");
      expect(row.type, GlobalNotificationType.error);
    });

    test('the lock is released after a failed pass', () async {
      // The `finally` is what guarantees this now that the exception is not
      // swallowed on the way out: a pass that throws must not leave `_linking`
      // set, or every later run reports "unavailable" forever.
      await build(autoSweep: false, withLinker: realLinker());
      browse.connected = true;
      browse.stuckLoading = true;

      await expectLater(
        provider.linkLibrary(),
        throwsA(isA<RommLinkPassException>()),
      );
      await expectLater(
        provider.linkLibrary(),
        throwsA(isA<RommLinkPassException>()),
        reason:
            'a second attempt must reach the linker, not the in-flight guard',
      );
    });

    test('a pass finishing after dispose neither notifies nor throws', () async {
      // Rewritten from "a dispose mid-pass is not followed by a sweep", whose
      // premise was the connect path running the pass before the sweep. The
      // pass is user-initiated now, which makes this case *more* likely rather
      // than less: it runs for minutes on a large library and the user is free
      // to leave Settings while it does.
      await build(autoSweep: false);
      browse.connected = true;
      linker.result = const RommLinkPassSummary(
        rowsAdded: 1,
        linkedRomnames: ['A'],
      );
      var notifications = 0;
      provider.addListener(() => notifications++);

      linker.hold();
      final pending = provider.linkLibrary();
      provider.dispose();
      linker.release();

      await expectLater(pending, completes);
      expect(
        notifications,
        0,
        reason: 'notifyListeners on a disposed ChangeNotifier throws',
      );
    });
  });

  // What the Tools row says for each way a pass can end. The pass ran (the
  // recording linker returns [result]); the row has to tell the user whether
  // RomM was actually checked.
  group('the Tools row', () {
    final serverError = RommException(
      'Request failed (500)',
      statusCode: 500,
      kind: RommFailure.serverError,
    );

    Future<({int? linked, GlobalNotificationData row})> runWith(
      RommLinkPassSummary result,
    ) async {
      await build(autoSweep: false);
      browse.connected = true;
      linker.result = result;
      GlobalNotificationService().notifier.value = [];
      addTearDown(() => GlobalNotificationService().notifier.value = []);
      final linked = await RommLinkRunner.run(strings: _linkStrings);
      final row = GlobalNotificationService().notifier.value.firstWhere(
        (n) => n.id == RommLinkRunner.notificationId,
      );
      return (linked: linked, row: row);
    }

    test('every platform failing says why, as an error', () async {
      final outcome = await runWith(
        RommLinkPassSummary(
          platformFailures: 2,
          systemsFailed: 2,
          firstFailure: RommException(
            'Request failed (500)',
            statusCode: 500,
            kind: RommFailure.serverError,
          ),
        ),
      );

      expect(outcome.linked, isNull);
      expect(
        outcome.row.message,
        'The RomM server answered with an error (500).',
      );
      expect(outcome.row.type, GlobalNotificationType.error);
    });

    test('some systems failing says how many, with what was linked', () async {
      final outcome = await runWith(
        RommLinkPassSummary(
          platformsProcessed: 3,
          platformFailures: 1,
          systemsFailed: 1,
          rowsAdded: 5,
          firstFailure: serverError,
        ),
      );

      expect(outcome.linked, 5);
      expect(outcome.row.message, 'Linked 5 games; 1 systems unread');
      expect(outcome.row.type, GlobalNotificationType.info);
    });

    test(
      'some systems failing with nothing new linked still says so',
      () async {
        final outcome = await runWith(
          RommLinkPassSummary(
            platformsProcessed: 2,
            platformFailures: 1,
            systemsFailed: 1,
            firstFailure: serverError,
          ),
        );

        expect(outcome.row.message, 'Linked 0 games; 1 systems unread');
        expect(outcome.row.type, GlobalNotificationType.info);
      },
    );

    test('links that could not be saved, with others saved, count as failed '
        'systems', () async {
      final outcome = await runWith(
        const RommLinkPassSummary(
          platformsProcessed: 2,
          rowsAdded: 2,
          rowsFailed: 3,
          systemsFailed: 1,
        ),
      );

      expect(outcome.row.message, 'Linked 2 games; 1 systems unread');
    });

    test('only links that could not be saved, nothing saved: linking '
        'failed', () async {
      final outcome = await runWith(
        const RommLinkPassSummary(
          platformsProcessed: 1,
          rowsFailed: 4,
          systemsFailed: 1,
        ),
      );

      expect(outcome.linked, isNull);
      expect(outcome.row.message, 'Linking failed');
      expect(outcome.row.type, GlobalNotificationType.error);
    });

    test('a pass that linked games is unchanged', () async {
      final outcome = await runWith(
        const RommLinkPassSummary(platformsProcessed: 2, rowsAdded: 3),
      );
      expect(outcome.linked, 3);
      expect(outcome.row.message, 'Linked 3 games');
      expect(outcome.row.type, GlobalNotificationType.success);
    });

    test('failed platforms and failed writes, nothing saved: the partial row, '
        'not "linking failed"', () async {
      final outcome = await runWith(
        RommLinkPassSummary(
          platformsProcessed: 1,
          platformFailures: 1,
          rowsFailed: 2,
          systemsFailed: 2,
          firstFailure: serverError,
        ),
      );

      expect(outcome.row.message, 'Linked 0 games; 2 systems unread');
      expect(outcome.row.type, GlobalNotificationType.info);
    });

    test('a pass that never reached the server (all linked) is nothing '
        'new', () async {
      final outcome = await runWith(const RommLinkPassSummary());

      expect(outcome.row.message, 'Nothing new to link');
    });

    test('a pass with nothing new is unchanged', () async {
      final outcome = await runWith(
        const RommLinkPassSummary(platformsProcessed: 2),
      );
      expect(outcome.linked, 0);
      expect(outcome.row.message, 'Nothing new to link');
    });
  });

  // NEO-303: a disconnect leaves RomM the save provider, so reconnecting has
  // to pick up the uploads that waited meanwhile, as the first connect does.
  group('reconnecting while RomM stayed the save provider', () {
    test('each connect retries the waiting uploads', () async {
      await build();
      browse.goOnline();
      await pumpEventQueue();
      expect(events, ['sweep']);

      browse.goOffline();
      await pumpEventQueue();
      expect(
        SyncManager.instance.activeProviderId,
        RomMSyncProvider.kProviderId,
      );
      expect(events, ['sweep'], reason: 'nothing runs while disconnected');

      browse.goOnline();
      await pumpEventQueue();
      expect(events, ['sweep', 'sweep']);
    });

    test('each connect and disconnect tells listeners, so a list already '
        'open redraws the waiting mark', () async {
      await build();
      var managerNotified = 0;
      void count() => managerNotified++;
      SyncManager.instance.addListener(count);
      addTearDown(() => SyncManager.instance.removeListener(count));

      browse.goOnline();
      await pumpEventQueue();
      expect(provider.awaitingConnection, isFalse);
      expect(managerNotified, greaterThan(0));

      managerNotified = 0;
      browse.goOffline();
      await pumpEventQueue();
      expect(provider.awaitingConnection, isTrue);
      expect(managerNotified, greaterThan(0));
    });
  });
}
