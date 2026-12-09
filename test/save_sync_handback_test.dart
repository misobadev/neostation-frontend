import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/main.dart' show NoFocusTraversalPolicy;
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/screens/romm_screen/romm_browse_screen.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/sync/i_sync_provider.dart';
import 'package:neostation/sync/providers/neo_sync_adapter.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/sync/sync_manager.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';
import 'romm_save_inventory_fakes.dart' show InventoryConnection;

/// Signing out of RomM leaves RomM in charge of save sync (NEO-303).
///
/// Disconnecting used to hand save sync to NeoSync behind the user's back: the
/// setting flipped and was saved, so the RomM server they meant to come back to
/// had quietly stopped being where their saves went. Now the choice stays put.
/// RomM is shown as not connected — the Saves tab and each game's sync mark say
/// so — nothing syncs while it is, and reconnecting picks up where it left off.
/// Choosing another provider is the user's call, through the toggle.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final dbHelper = DatabaseTestHelper();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('xyz.luan/gamepads'),
          (call) async => <dynamic>[],
        );
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() async {
    CredentialStore.debugUseBackends(
      secure: MemoryBackend(),
      file: MemoryBackend(),
    );
    await dbHelper.setUp();
    SfxService().setEnabled(false);
    GlobalNotificationService().notifier.value = [];
    // Static, so it survives between tests; a foreign owner makes the screen
    // start from the top rather than restoring another test's cursor.
    RommBrowseScreen.position.owner = 'unrelated';
    SyncManager.instance.register(
      _FakeProvider(NeoSyncAdapter.kProviderId, 'NeoSync'),
    );
    SyncManager.instance.register(
      _FakeProvider(RomMSyncProvider.kProviderId, 'RomM'),
    );
  });

  tearDown(() async {
    // The manager is a singleton, so an un-torn-down registration leaks into
    // every later test in the run.
    SyncManager.instance.unregister(RomMSyncProvider.kProviderId);
    SyncManager.instance.unregister(NeoSyncAdapter.kProviderId);
    RommService.debugUseHttpClient(null);
    CredentialStore.debugReset();
    await dbHelper.tearDown();
  });

  http.Response json(Object body) => http.Response(
    jsonEncode(body),
    200,
    headers: const {'content-type': 'application/json'},
  );

  /// A RomM server with an empty library that accepts the API key.
  void serveLibrary() {
    RommService.debugUseHttpClient(
      MockClient((request) async {
        switch (request.url.path) {
          case '/api/users/me':
            return json({'username': 'tester'});
          case '/api/platforms':
          case '/api/collections':
          case '/api/collections/virtual':
            return json([]);
          case '/api/roms':
            return json({'items': [], 'total': 0});
        }
        return http.Response('not found', 404);
      }),
    );
  }

  /// The setup talks to the scripted server, which needs the real clock
  /// rather than the widget tester's fake one.
  Future<RommProvider> connected(WidgetTester tester) async {
    late RommProvider provider;
    await tester.runAsync(() async {
      serveLibrary();
      provider = RommProvider();
      final error = await provider.connect(
        serverUrl: 'https://romm.local',
        apiKey: 'test-key',
      );
      expect(error, isNull, reason: 'the scripted server accepts the key');
    });
    addTearDown(provider.dispose);
    return provider;
  }

  /// Lets the wall clock move on: the navigator throttles keys and ignores
  /// them for a moment after a layer activates, measured with `DateTime.now()`.
  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 320)),
    );
    await tester.pump();
  }

  Future<void> pumpBrowser(WidgetTester tester, RommProvider provider) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1280, 720)),
        child: ScreenUtilInit(
          designSize: const Size(1280, 720),
          builder: (context, child) => FocusTraversalGroup(
            policy: NoFocusTraversalPolicy(),
            child: MaterialApp(
              localizationsDelegates:
                  FlutterLocalization.instance.localizationsDelegates,
              supportedLocales: FlutterLocalization.instance.supportedLocales,
              theme: ThemeData(
                extensions: <ThemeExtension<dynamic>>[CornerRadii.m()],
              ),
              home: MultiProvider(
                providers: [
                  ChangeNotifierProvider<RommProvider>.value(value: provider),
                  // The real config provider over the test database, so a
                  // save-sync choice written from here lands in user_config.
                  ChangeNotifierProvider<SqliteConfigProvider>(
                    create: (_) => SqliteConfigProvider(),
                  ),
                  ChangeNotifierProvider<SyncManager>.value(
                    value: SyncManager.instance,
                  ),
                ],
                child: const Scaffold(body: RommBrowseScreen()),
              ),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  /// The save-sync provider stored in the database, as the next launch reads.
  Future<String?> storedProvider() async {
    final db = await SqliteService.getDatabase();
    final rows = await db.rawQuery(
      'SELECT active_sync_provider FROM user_config WHERE id = 1',
    );
    return rows.isEmpty ? null : rows.first['active_sync_provider'] as String?;
  }

  List<String> notified() => [
    for (final n in GlobalNotificationService().notifier.value) n.message,
  ];

  /// Makes [providerId] the save provider, in memory and in the database, as
  /// a launch with that setting would find it.
  Future<void> startWith(String providerId) async {
    final db = await SqliteService.getDatabase();
    await db.rawInsert(
      'INSERT INTO user_config (id, active_sync_provider) VALUES (1, ?)',
      [providerId],
    );
    await SyncManager.instance.setActive(providerId, persist: (_) async {});
  }

  Future<void> pressDisconnect(WidgetTester tester) async {
    await tester.tap(
      find.byTooltip(AppLocale.en[AppLocale.rommDisconnect] as String),
    );
    await settle(tester);
  }

  for (final owner in [
    RomMSyncProvider.kProviderId,
    NeoSyncAdapter.kProviderId,
  ]) {
    testWidgets('disconnecting RomM in the library leaves save sync with '
        '$owner and saves nothing', (tester) async {
      await tester.runAsync(() => startWith(owner));
      final provider = await connected(tester);
      await pumpBrowser(tester, provider);
      var notifications = 0;
      void listener() => notifications++;
      SyncManager.instance.addListener(listener);
      addTearDown(() => SyncManager.instance.removeListener(listener));

      await pressDisconnect(tester);

      expect(provider.isConnected, isFalse);
      expect(SyncManager.instance.activeProviderId, owner);
      expect(
        notifications,
        0,
        reason: 'the save provider did not change, so nothing announced it',
      );
      // Read back from the database: the next launch must find the provider
      // the user chose, not one the disconnect picked for them.
      expect(await tester.runAsync(storedProvider), owner);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the disconnect notice says it happened, not the button\'s '
      'name', (tester) async {
    await tester.runAsync(() => startWith(RomMSyncProvider.kProviderId));
    final provider = await connected(tester);
    await pumpBrowser(tester, provider);

    await pressDisconnect(tester);

    expect(notified(), ['Disconnected from RomM']);
  });

  group('waiting for a connection', () {
    test('signed-out RomM waits for its server, and stops once connected', () {
      final connection = InventoryConnection()..connected = false;
      addTearDown(connection.dispose);
      final sync = RomMSyncProvider(
        connection,
        NeoSyncProvider(NeoSyncService()),
        autoSweep: false,
      );
      addTearDown(sync.dispose);

      expect(sync.isAuthenticated, isFalse);
      expect(sync.awaitingConnection, isTrue);

      connection.connected = true;
      expect(sync.awaitingConnection, isFalse);
    });

    // While disconnected the waiting mark speaks for every game. A per-game
    // error recorded then would outlive the reconnect, leaving each game the
    // user merely passed over marked red until it was checked again.
    for (final (hook, run)
        in <(String, Future<SyncResult> Function(RomMSyncProvider, GameModel))>[
          ('a highlight', (sync, game) => sync.detectGameSaveFiles(game)),
          ('a launch', (sync, game) => sync.syncGameSavesBeforeLaunch(game)),
          (
            'a game closing',
            (sync, game) => sync.syncGameSavesAfterClose(game),
          ),
        ]) {
      test('$hook while disconnected records no error to outlive a '
          'reconnect', () async {
        final connection = InventoryConnection();
        addTearDown(connection.dispose);
        final sync = RomMSyncProvider(
          connection,
          NeoSyncProvider(NeoSyncService()),
          autoSweep: false,
        );
        addTearDown(sync.dispose);
        // Sync off for the game, so a check while connected records its
        // state without needing a server: what the reconnect will show.
        final game = GameModel(
          romname: 'Chrono.sfc',
          realname: 'Chrono',
          name: 'Chrono',
          year: '',
          developer: '',
          publisher: '',
          genre: '',
          players: '',
          rating: 0,
          cloudSyncEnabled: false,
        );
        await sync.detectGameSaveFiles(game);
        final known = sync.getGameSyncState(game.romname);
        expect(known?.status, GameSyncStatus.disabled);

        connection.connected = false;
        var notifications = 0;
        sync.addListener(() => notifications++);
        final result = await run(sync, game);

        // What was known stands, untouched, for the reconnect to show.
        expect(sync.getGameSyncState(game.romname), same(known));
        expect(notifications, 0, reason: 'nothing about the game changed');
        // Still a failure to the caller: nothing was synced, for want of a
        // connection.
        expect(result.success, isFalse);
        expect(result.error, SyncError.authRequired);
      });
    }

    test('signed-out NeoSync waits for nothing: not using it is normal', () {
      final adapter = NeoSyncAdapter(NeoSyncProvider(NeoSyncService()));
      addTearDown(adapter.dispose);

      expect(adapter.isAuthenticated, isFalse);
      expect(adapter.awaitingConnection, isFalse);
    });
  });
}

/// Minimal [ISyncProvider] stand-in: these tests only exercise registration and
/// active-id bookkeeping, so every transfer method is left unimplemented.
class _FakeProvider implements ISyncProvider {
  _FakeProvider(this.providerId, this._name);

  @override
  final String providerId;

  final String _name;

  @override
  SyncProviderMeta get meta => SyncProviderMeta(
    id: providerId,
    name: _name,
    description: '',
    author: '',
  );

  @override
  SyncProviderStatus get status => SyncProviderStatus.connected;

  @override
  bool get isAuthenticated => true;

  @override
  bool get awaitingConnection => false;

  @override
  String? get lastError => null;

  @override
  Future<void> initialize() async {}

  @override
  void dispose() {}

  @override
  Future<SyncResult> login() async => SyncResult.ok();

  @override
  Future<void> logout() async {}

  @override
  Future<SyncResult> uploadSave(
    String gameId,
    File file, {
    String? customFileName,
  }) async => SyncResult.ok();

  @override
  Future<SyncResult> downloadSave(String gameId, String fileId) async =>
      SyncResult.ok();

  @override
  Future<List<SyncFile>> listSaves({String? gameId}) async => const [];

  @override
  Future<SyncResult> fullSync() async => SyncResult.ok();

  @override
  Future<SyncResult> detectGameSaveFiles(GameModel game) async =>
      SyncResult.ok();

  @override
  GameSyncState? getGameSyncState(String gameId) => null;

  @override
  Future<SyncResult> syncGameSavesBeforeLaunch(
    GameModel game, {
    SyncDeadline? deadline,
  }) async => SyncResult.ok();

  @override
  Future<SyncResult> syncGameSavesAfterClose(GameModel game) async =>
      SyncResult.ok();

  @override
  Future<void> updateGameCloudSyncEnabled(String gameId, bool enabled) async {}

  @override
  Future<bool> rebaselineIgnoredDownload(
    String path, {
    String? expectedHash,
  }) async => false;

  @override
  Future<bool> markChangedOnBothSides(String path) async => false;

  @override
  Future<bool> canRecordLaunchDownloadsFor(String? account) async => true;

  @override
  Future<SyncQuota?> getQuota() async => null;

  @override
  Future<SyncResult> deleteRemote(String fileId) async => SyncResult.ok();
}
