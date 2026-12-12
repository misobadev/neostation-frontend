import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/main.dart' show NoFocusTraversalPolicy;
import 'package:neostation/models/romm_asset.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/neo_sync_content.dart';
import 'package:neostation/screens/romm_screen/romm_connect_content.dart';
import 'package:neostation/screens/saves_screen/romm_save_artwork.dart';
import 'package:neostation/screens/saves_screen/romm_saves_content.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/custom_save_folders_panel.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/custom_save_folders_view.dart';
import 'package:neostation/screens/saves_screen/saves_tab.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/billing_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/notification_service.dart';
import 'package:neostation/services/romm_service.dart' show RommException;
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/sync/sync_manager.dart';
import 'package:neostation/themes/corner_radii.dart';
import 'package:neostation/utils/gamepad_translator.dart';
import 'package:neostation/widgets/core_footer.dart' show GamepadControl;
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'gamepad_test_clock.dart';

import 'romm_save_inventory_fakes.dart'
    show InventoryConnection, InventorySync, inventoryAsset;

class _SignedOut extends AuthService {
  @override
  Future<Map<String, dynamic>> getProfile() async => {'success': false};
}

class _Notifications extends NotificationService {
  _Notifications({required super.authService});

  // No socket was opened; avoid the real service scheduling a disconnect
  // notification after the test has disposed it.
  @override
  void disconnect() {}
}

class _SweepingSync extends InventorySync
    with ChangeNotifier
    implements RomMSyncProvider {
  _SweepingSync() : super('romm');

  @override
  final ValueNotifier<Future<SyncResult>?> runningSweep = ValueNotifier(null);

  /// Read by the connected RomM panel's caption, which only names the owner
  /// when it is signed in.
  @override
  bool get isAuthenticated => true;
}

/// A connection that accepts whatever the form sends, recording it, and
/// disconnects without touching stored credentials.
class _ConnectingConnection extends InventoryConnection {
  _ConnectingConnection({bool connected = false}) {
    this.connected = connected;
  }

  /// Each attempt's server URL and API key.
  final List<(String, String)> attempts = [];

  /// When set, a connect waits for it, as a slow server keeps the form busy.
  Completer<void>? gate;

  int disconnects = 0;

  @override
  Future<RommException?> connect({
    required String serverUrl,
    String username = '',
    String password = '',
    String apiKey = '',
  }) async {
    attempts.add((serverUrl, apiKey));
    await gate?.future;
    connected = true;
    notifyListeners();
    return null;
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
    connected = false;
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = SyncManager.instance;
  late InventoryConnection connection;
  late _SweepingSync romm;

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
    SfxService().setEnabled(false);
  });

  setUp(() {
    resetGamepadClock();
    // The gamepad events below use Android's key names, so they translate
    // the same whatever the host is.
    GamepadEventTranslator.debugOperatingSystem = 'android';
    GlobalNotificationService().notifier.value = [];
    connection = InventoryConnection();
    connection.inventory.load = () async => [
      inventoryAsset('Game.srm'),
      inventoryAsset('Game.state', state: true),
    ];
    romm = _SweepingSync();
    manager.register(romm);
    manager.register(InventorySync('neosync'));
  });
  tearDown(() {
    GamepadEventTranslator.debugOperatingSystem = null;
    restoreGamepadClock();
    manager.unregister('romm');
    manager.unregister('neosync');
    romm.runningSweep.dispose();
    romm.dispose();
    connection.dispose();
  });

  /// Builds [tab] and, with [settle], lets it finish loading. Without, it only
  /// pumps a few frames: the busy bar animates for as long as loading lasts,
  /// and settling would run fake time on past any timeout loading has.
  Future<void> pumpTab(
    WidgetTester tester, {
    Size size = const Size(1280, 720),
    double textScale = 1,
    Widget tab = const SavesTab(),
    bool settle = true,
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(640, 480),
        minTextAdapt: true,
        builder: (context, child) => MaterialApp(
          localizationsDelegates:
              FlutterLocalization.instance.localizationsDelegates,
          supportedLocales: FlutterLocalization.instance.supportedLocales,
          theme: ThemeData(
            extensions: [CornerRadii.m()],
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xff6258ff),
              brightness: Brightness.dark,
            ),
          ),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!,
          ),
          home: MultiProvider(
            providers: [
              ChangeNotifierProvider<SyncManager>.value(value: manager),
              ChangeNotifierProvider<RommProvider>.value(value: connection),
              // Lazy: only the save-sync toggle reads it, to store the choice.
              ChangeNotifierProvider<SqliteConfigProvider>(
                create: (_) => SqliteConfigProvider(),
              ),
              ChangeNotifierProvider<AuthService>(create: (_) => _SignedOut()),
              ChangeNotifierProvider(create: (_) => BillingService()),
              ChangeNotifierProvider(
                create: (_) => NeoSyncProvider(NeoSyncService()),
              ),
              ChangeNotifierProvider<NotificationService>(
                create: (context) =>
                    _Notifications(authService: context.read<AuthService>()),
              ),
            ],
            child: RepaintBoundary(
              key: const ValueKey('saves-preview'),
              child: Scaffold(
                body: FocusTraversalGroup(
                  policy: NoFocusTraversalPolicy(),
                  child: tab,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      for (var i = 0; i < 3; i++) {
        await tester.pump();
      }
    }
  }

  /// Advances past the navigator's activation grace.
  Future<void> pastGrace(WidgetTester tester) async {
    advanceGamepadClock(const Duration(milliseconds: 180));
    await tester.pump();
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
    await pastGrace(tester);
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  /// Through the real plugin channel, including translation and dispatch.
  Future<void> send(
    WidgetTester tester,
    String key,
    double value, {
    String type = 'analog',
  }) => tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    'xyz.luan/gamepads',
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('onGamepadEvent', {
        'gamepadId': 'pad',
        'time': 0,
        'type': type,
        'key': key,
        'value': value,
      }),
    ),
    (_) {},
  );

  Future<void> pull(
    WidgetTester tester,
    String axis, {
    bool settle = true,
  }) async {
    for (final value in [1.0, 0.0]) {
      await pastGrace(tester);
      await send(tester, axis, value);
      if (settle) await tester.pumpAndSettle();
    }
  }

  /// Messages posted to the app's notification popups, oldest first.
  List<String> notified() => [
    for (final n in GlobalNotificationService().notifier.value) n.message,
  ];

  /// Whether the box keyed [key] wears the controller-focus glow.
  bool glows(WidgetTester tester, String key) {
    final box = find.byKey(ValueKey(key));
    final glow = Theme.of(tester.element(box)).colorScheme.primary
        .withValues(alpha: 0.3);
    final decoration =
        tester.widget<AnimatedContainer>(box).decoration! as BoxDecoration;
    return decoration.boxShadow!.any((shadow) => shadow.color == glow);
  }

  bool filterFocused(WidgetTester tester, int filter) =>
      glows(tester, 'save-filter-$filter');

  testWidgets(
    'defaults to NeoSync, follows RomM selection, and switches back',
    (tester) async {
      await pumpTab(tester);
      expect(find.byType(NeoSyncContent), findsOneWidget);
      expect(connection.inventory.calls, 0);
      await manager.setActive('romm', persist: (_) async {});
      await tester.pumpAndSettle();
      expect(find.byType(RommSavesContent), findsOneWidget);
      expect(find.byType(NeoSyncContent), findsNothing);
      expect(find.text('Game.srm'), findsOneWidget);
      expect(find.text('Game.state'), findsOneWidget);
      expect(romm.calls, 0);
      await manager.setActive('neosync', persist: (_) async {});
      await tester.pumpAndSettle();
      expect(find.byType(NeoSyncContent), findsOneWidget);
      expect(find.byType(RommSavesContent), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('disconnected RomM offers reconnection without a NeoSync login', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.connected = false;
    await pumpTab(tester);
    expect(find.byType(RommConnectContent), findsOneWidget);
    expect(find.byType(NeoSyncContent), findsNothing);
    expect(connection.inventory.calls, 0);
    expect(
      tester.widget<RommConnectContent>(find.byType(RommConnectContent)).onBack,
      isNotNull,
      reason: 'B leaves for Systems, as it does from the connected saves',
    );
  });

  // NEO-303: a RomM disconnect no longer moves save sync to NeoSync behind the
  // user's back. RomM stays the save provider, shown as not connected, and the
  // connection form is where the user either reconnects or chooses another
  // provider — so the toggle the connected view has must be here too, reachable
  // by the controller.
  group('the connection form while RomM owns save sync', () {
    final dbHelper = DatabaseTestHelper();

    setUp(() async {
      // The toggle stores the choice, which goes through the config database.
      await dbHelper.setUp();
      connection.connected = false;
    });

    tearDown(() => dbHelper.tearDown());

    String en(String key) => AppLocale.en[key] as String;

    final toggleLabel = find.text(en(AppLocale.rommUseForSaveSync));
    final waiting = find.text(en(AppLocale.rommSaveSyncWaiting));

    /// What A on the Connect button says with the form still empty: proof the
    /// cursor was on Connect, since nothing else in the form answers so.
    final credentialsRequired = en(AppLocale.rommCredentialsRequired);

    Future<void> down(WidgetTester tester, int times) async {
      for (var i = 0; i < times; i++) {
        await press(tester, LogicalKeyboardKey.arrowDown);
      }
    }

    /// [tab] holding focus on a node inside the harness's no-traversal group.
    ///
    /// The harness's MaterialApp lacks the app's `appShortcuts()`
    /// (lib/utils/app_shortcuts.dart), which on desktop drops Flutter's
    /// `DirectionalFocusIntent` so the arrow keys never move focus; on Android
    /// the controller arrives through the gamepad plugin, not focus traversal.
    /// Without it a bare arrow key here would traverse into the URL field,
    /// which the app never lets happen, and the controller would then type
    /// instead of moving.
    Widget held(Widget tab) => Focus(autofocus: true, child: tab);

    bool anyFieldFocused(WidgetTester tester) => tester
        .widgetList<TextField>(find.byType(TextField))
        .any((field) => field.focusNode!.hasFocus);

    testWidgets('it says why nothing syncs, and offers the toggle, on', (
      tester,
    ) async {
      await manager.setActive('romm', persist: (_) async {});
      await pumpTab(tester, tab: held(const SavesTab()));

      expect(find.byType(RommConnectContent), findsOneWidget);
      expect(toggleLabel, findsOneWidget);
      expect(waiting, findsOneWidget);
      expect(
        tester
            .widget<Switch>(
              find.descendant(
                of: find
                    .ancestor(of: toggleLabel, matching: find.byType(Row))
                    .first,
                matching: find.byType(Switch),
              ),
            )
            .value,
        isTrue,
      );
      // Below Connect, which is still the form's main action.
      expect(
        tester.getTopLeft(toggleLabel).dy,
        greaterThan(tester.getTopLeft(find.byType(GamepadControl)).dy),
      );
      expect(
        tester.getTopLeft(waiting).dy,
        greaterThan(tester.getTopLeft(toggleLabel).dy),
      );
      expect(tester.takeException(), isNull);
    });

    for (final apiKey in [false, true]) {
      // Password mode walks URL, mode, username, password, Connect; API-key
      // mode walks URL, mode, key, Connect. The toggle comes after Connect.
      final connectSlot = apiKey ? 3 : 4;

      testWidgets('the controller reaches Connect and then the toggle '
          '(API key: $apiKey)', (tester) async {
        await manager.setActive('romm', persist: (_) async {});
        await pumpTab(tester, tab: held(const SavesTab()));
        if (apiKey) {
          await press(tester, LogicalKeyboardKey.arrowDown); // the mode switch
          await press(tester, LogicalKeyboardKey.arrowRight); // API key
          await down(tester, connectSlot - 1);
        } else {
          await down(tester, connectSlot);
        }

        // On Connect, A still tries to connect.
        await press(tester, LogicalKeyboardKey.enter);
        expect(notified(), [
          apiKey ? en(AppLocale.rommApiKeyRequired) : credentialsRequired,
        ]);
        expect(manager.activeProviderId, 'romm');

        // One more is the toggle, and A turns RomM off for save sync.
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.enter);
        expect(manager.activeProviderId, 'neosync');
        expect(find.byType(NeoSyncContent), findsOneWidget);
        expect(find.byType(RommConnectContent), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('the toggle is the last stop: one more wraps to the URL '
          '(API key: $apiKey)', (tester) async {
        await manager.setActive('romm', persist: (_) async {});
        await pumpTab(tester, tab: held(const SavesTab()));
        if (apiKey) {
          await press(tester, LogicalKeyboardKey.arrowDown);
          await press(tester, LogicalKeyboardKey.arrowRight);
          await down(tester, connectSlot + 1);
        } else {
          await down(tester, connectSlot + 2);
        }

        await press(tester, LogicalKeyboardKey.enter);
        expect(anyFieldFocused(tester), isTrue, reason: 'A opened the URL');
        expect(manager.activeProviderId, 'romm');
        expect(notified(), isEmpty);
      });
    }

    testWidgets('a tap on the toggle hands save sync to NeoSync too', (
      tester,
    ) async {
      await manager.setActive('romm', persist: (_) async {});
      await pumpTab(tester, tab: held(const SavesTab()));

      await tester.tap(toggleLabel);
      await tester.pumpAndSettle();

      expect(manager.activeProviderId, 'neosync');
      expect(find.byType(NeoSyncContent), findsOneWidget);
      // Stored, so the next launch starts on NeoSync too.
      final db = await SqliteService.getDatabase();
      final rows = await db.rawQuery(
        'SELECT active_sync_provider FROM user_config',
      );
      expect(rows.single['active_sync_provider'], 'neosync');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Connect still connects from its slot, and RomM keeps save '
        'sync', (tester) async {
      await manager.setActive('romm', persist: (_) async {});
      final connecting = _ConnectingConnection();
      addTearDown(connecting.dispose);
      await pumpTab(
        tester,
        tab: held(
          ChangeNotifierProvider<RommProvider>.value(
            value: connecting,
            child: const SavesTab(),
          ),
        ),
      );
      await press(tester, LogicalKeyboardKey.arrowDown); // the mode switch
      await press(tester, LogicalKeyboardKey.arrowRight); // API key
      // Filled in without focusing them, so the cursor stays the controller's.
      final fields = find.byType(TextField);
      tester.widget<TextField>(fields.at(0)).controller!.text =
          'https://romm.test';
      tester.widget<TextField>(fields.at(1)).controller!.text = 'rmm_key';
      await down(tester, 2); // past the key, to Connect
      await press(tester, LogicalKeyboardKey.enter);

      expect(connecting.attempts, [('https://romm.test', 'rmm_key')]);
      expect(manager.activeProviderId, 'romm');
      expect(find.byType(RommSavesContent), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    for (final onToggle in [false, true]) {
      testWidgets('B still leaves (cursor on the toggle: $onToggle)', (
        tester,
      ) async {
        await manager.setActive('romm', persist: (_) async {});
        var backs = 0;
        await pumpTab(
          tester,
          tab: held(RommConnectContent(onBack: () => backs++)),
        );
        if (onToggle) await down(tester, 5);
        await press(tester, LogicalKeyboardKey.backspace);
        expect(backs, 1);
        expect(manager.activeProviderId, 'romm');
      });
    }

    testWidgets('in the RomM tab the toggle goes once it is off, and the '
        'cursor lands on Connect', (tester) async {
      await manager.setActive('romm', persist: (_) async {});
      // The RomM tab's form: no back action of its own.
      await pumpTab(tester, tab: held(const RommConnectContent()));
      await down(tester, 5); // the toggle
      await press(tester, LogicalKeyboardKey.enter);

      expect(manager.activeProviderId, 'neosync');
      expect(find.byType(RommConnectContent), findsOneWidget);
      expect(toggleLabel, findsNothing);
      expect(waiting, findsNothing);
      // The cursor was on the row that went; it is on Connect now.
      await press(tester, LogicalKeyboardKey.enter);
      expect(notified(), [credentialsRequired]);
      expect(tester.takeException(), isNull);
    });

    testWidgets('with NeoSync owning save sync the form is as it was', (
      tester,
    ) async {
      await pumpTab(tester, tab: held(const RommConnectContent()));
      expect(manager.activeProviderId, 'neosync');
      expect(toggleLabel, findsNothing);
      expect(waiting, findsNothing);

      // URL, mode, username, password, Connect — and then round to the URL.
      await down(tester, 4);
      await press(tester, LogicalKeyboardKey.enter);
      expect(notified(), [credentialsRequired]);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      expect(anyFieldFocused(tester), isTrue, reason: 'A opened the URL');
      expect(manager.activeProviderId, 'neosync');
    });

    /// Whether the save-sync toggle row wears the cursor: its border takes
    /// the theme's primary colour when selected, the outline otherwise.
    bool toggleSelected(WidgetTester tester) {
      final primary = Theme.of(tester.element(toggleLabel)).colorScheme.primary;
      return tester
          .widgetList<Container>(
            find.ancestor(of: toggleLabel, matching: find.byType(Container)),
          )
          .map((box) => box.decoration)
          .whereType<BoxDecoration>()
          .any(
            (d) =>
                d.border is Border &&
                (d.border! as Border).top.color == primary,
          );
    }

    /// A press without settling, for while Connect's spinner turns.
    Future<void> pressBusy(WidgetTester tester, LogicalKeyboardKey key) async {
      await pastGrace(tester);
      await tester.sendKeyEvent(key);
      await tester.pump();
    }

    testWidgets('the toggle ignores A while a connect is under way', (
      tester,
    ) async {
      // In the RomM tab a toggle mid-connect moved save sync to NeoSync, and
      // the connect then finishing took it back when NeoSync is signed out.
      await manager.setActive('romm', persist: (_) async {});
      final connecting = _ConnectingConnection()..gate = Completer<void>();
      addTearDown(connecting.dispose);
      await pumpTab(
        tester,
        tab: held(
          ChangeNotifierProvider<RommProvider>.value(
            value: connecting,
            child: const RommConnectContent(),
          ),
        ),
      );
      await press(tester, LogicalKeyboardKey.arrowDown); // the mode switch
      await press(tester, LogicalKeyboardKey.arrowRight); // API key
      final fields = find.byType(TextField);
      tester.widget<TextField>(fields.at(0)).controller!.text =
          'https://romm.test';
      tester.widget<TextField>(fields.at(1)).controller!.text = 'rmm_key';
      await down(tester, 2); // Connect
      await pressBusy(tester, LogicalKeyboardKey.enter);
      expect(connecting.attempts, hasLength(1));

      expect(toggleSelected(tester), isFalse, reason: 'on Connect');
      await pressBusy(tester, LogicalKeyboardKey.arrowDown); // the toggle
      // The cursor did reach it, so A below is pressed on the toggle, not on
      // Connect again.
      expect(toggleSelected(tester), isTrue);
      await pressBusy(tester, LogicalKeyboardKey.enter);
      expect(manager.activeProviderId, 'romm');

      connecting.gate!.complete();
      await tester.pumpAndSettle();
      expect(connecting.isConnected, isTrue);
      expect(manager.activeProviderId, 'romm');
      expect(tester.takeException(), isNull);
    });

    testWidgets('the form\'s own Disconnect leaves RomM the save provider', (
      tester,
    ) async {
      await manager.setActive('romm', persist: (_) async {});
      final connecting = _ConnectingConnection(connected: true);
      addTearDown(connecting.dispose);
      await pumpTab(
        tester,
        tab: held(
          ChangeNotifierProvider<RommProvider>.value(
            value: connecting,
            child: const RommConnectContent(),
          ),
        ),
      );
      expect(find.byType(TextField), findsNothing, reason: 'connected view');

      await down(tester, 3); // Browse, save sync, concurrency, Disconnect
      await press(tester, LogicalKeyboardKey.enter);

      expect(connecting.disconnects, 1);
      expect(manager.activeProviderId, 'romm');
      // The sign-in form, saying why nothing syncs and offering the way out.
      expect(find.byType(TextField), findsWidgets);
      expect(toggleLabel, findsOneWidget);
      expect(waiting, findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a provider change made elsewhere shows on a form already '
        'open', (tester) async {
      // The RomM tab's form stays mounted while save sync changes hands
      // somewhere else (another tab, say).
      await pumpTab(tester, tab: held(const RommConnectContent()));
      expect(toggleLabel, findsNothing);

      await manager.setActive('romm', persist: (_) async {});
      await tester.pump();
      expect(toggleLabel, findsOneWidget);
      expect(waiting, findsOneWidget);

      await manager.setActive('neosync', persist: (_) async {});
      await tester.pump();
      expect(toggleLabel, findsNothing);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('a reconnect no frame saw still opens a new list', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    final before = tester.state(find.byType(RommSavesContent));
    connection.inventory.load = () async => [
      inventoryAsset('Other.srm', romId: 2, id: 5),
    ];

    // Another server: its IDs say nothing about the files listed before.
    connection.disconnectForTest();
    connection.reconnectForTest();
    await tester.pumpAndSettle();

    expect(tester.state(find.byType(RommSavesContent)), isNot(same(before)));
    expect(find.text('Other.srm'), findsOneWidget);
    expect(find.text('Game.srm'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('B on the connection form takes its back action', (tester) async {
    connection.connected = false;
    var backs = 0;
    var browses = 0;
    await pumpTab(
      tester,
      tab: RommConnectContent(onBack: () => backs++, onBrowse: () => browses++),
    );
    await press(tester, LogicalKeyboardKey.backspace);
    expect(backs, 1);
    expect(browses, 0, reason: 'browsing is not the way back here');
  });

  testWidgets('filter, refresh, and upload retry are usable', (tester) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    await tester.tap(find.byKey(const ValueKey('save-filter-1')));
    await tester.pumpAndSettle();
    expect(find.text('Game.srm'), findsOneWidget);
    expect(find.text('Game.state'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('save-filter-2')));
    await tester.pumpAndSettle();
    expect(find.text('Game.srm'), findsNothing);
    expect(find.text('Game.state'), findsOneWidget);
    final artwork = tester.widget<RommSaveArtwork>(
      find.byType(RommSaveArtwork).first,
    );
    await tester.tap(find.byKey(const ValueKey('save-refresh')));
    await tester.pumpAndSettle();
    expect(connection.inventory.calls, 2);
    final refreshed = tester.widget<RommSaveArtwork>(
      find.byType(RommSaveArtwork).first,
    );
    expect(refreshed.info, same(artwork.info));
    expect(refreshed.retryRevision, greaterThan(artwork.retryRevision));
    expect(romm.calls, 0);
    await tester.tap(find.byKey(const ValueKey('save-retry-uploads')));
    await tester.pumpAndSettle();
    expect(romm.calls, 1);
    expect(connection.inventory.calls, 3);
    // A failed retry is never text in the layout. The sync provider reports
    // it in a notification, which outlives this tab, so the tab adds none.
    romm.run = () async => SyncResult.fail(SyncError.networkError);
    await tester.tap(find.byKey(const ValueKey('save-retry-uploads')));
    await tester.pumpAndSettle();
    expect(romm.calls, 2);
    expect(find.textContaining('Some uploads failed'), findsNothing);
    expect(notified(), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('retry greys out and ignores presses while a sync runs', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    final button = find.byKey(const ValueKey('save-retry-uploads'));
    GamepadControl retry() => tester.widget<GamepadControl>(button);
    final idle = retry().backgroundColor;

    final sync = Completer<SyncResult>();
    romm.run = () => sync.future;
    await tester.tap(button);
    // The bar animates indefinitely, so pump rather than settle while busy.
    await tester.pump();
    expect(romm.calls, 1);
    expect(retry().label, 'Syncing...');
    expect(retry().backgroundColor, isNot(idle));
    expect(find.byType(LinearProgressIndicator), findsOneWidget);

    await tester.tap(button);
    await pastGrace(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
    await tester.pump();
    expect(romm.calls, 1, reason: 'neither a tap nor Y starts another');

    sync.complete(SyncResult.ok());
    await tester.pumpAndSettle();
    expect(retry().label, 'Retry uploads');
    expect(retry().backgroundColor, idle);
    expect(notified(), isEmpty);
  });

  testWidgets('the busy bar overlays the bottom edge without moving content', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    final details = find.byKey(const ValueKey('save-details'));
    final settled = tester.getRect(details);
    expect(find.byType(LinearProgressIndicator), findsNothing);

    final listing = connection.inventory.load;
    final pending = Completer<List<RommAsset>>();
    connection.inventory.load = () => pending.future;
    await tester.tap(find.byKey(const ValueKey('save-refresh')));
    // The bar animates indefinitely, so pump rather than settle while busy.
    await tester.pump();
    final bar = tester.getRect(find.byType(LinearProgressIndicator));
    expect(bar.bottom, 720);
    expect(bar.width, 1280);
    expect(tester.getRect(details), settled);

    pending.complete(await listing());
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(tester.getRect(details), settled);
  });

  testWidgets('game names are ready before the library is shown', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.inventory.load = () async => [
      inventoryAsset('Alpha.srm', time: 200),
      inventoryAsset('Beta.state', state: true, romId: 2, id: 2, time: 100),
    ];
    final names = Completer<void>();
    connection.inventory.loadRom = (id) async {
      await names.future;
      return RommRom.fromJson({
        'id': id,
        'name': id == 1 ? 'Alpha Quest' : 'Beta Saga',
      });
    };
    await pumpTab(tester, settle: false);
    // Held back: neither the panes nor the file-derived names appear.
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Alpha.srm'), findsNothing);
    expect(find.text('Alpha'), findsNothing);
    expect(find.text('Beta'), findsNothing);
    // Nor can the controller wander into the hidden panes.
    await pastGrace(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();

    names.complete();
    await tester.pumpAndSettle();
    expect(filterFocused(tester, 0), isTrue);
    expect(find.text('Alpha Quest'), findsWidgets);
    expect(find.text('Beta Saga'), findsOneWidget);
    expect(find.text('Alpha'), findsNothing);

    // States puts Beta first, in a newly built tile: its first frame must
    // already have the name, not the file's.
    await tester.tap(find.byKey(const ValueKey('save-filter-2')));
    await tester.pump();
    expect(find.text('Beta'), findsNothing);
    expect(find.text('Beta Saga'), findsWidgets);
    expect(tester.takeException(), isNull);
  });

  testWidgets('opens loading, never as an empty inventory', (tester) async {
    await pumpTab(tester);
    final listing = Completer<List<RommAsset>>();
    connection.inventory.load = () => listing.future;
    await manager.setActive('romm', persist: (_) async {});
    // The saves' first frame.
    await tester.pump();
    expect(find.byType(RommSavesContent), findsOneWidget);
    expect(find.text('Loading...'), findsOneWidget);
    expect(find.text('No online saves found'), findsNothing);

    listing.complete([inventoryAsset('Game.srm')]);
    await tester.pumpAndSettle();
    expect(find.text('Game.srm'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('cards name the platform and count each kind of file', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.inventory.load = () async => [
      inventoryAsset('Alpha.srm', time: 300),
      inventoryAsset('Alpha.state', state: true, time: 200),
      inventoryAsset('Alpha.state1', state: true, id: 2, time: 150),
      inventoryAsset('Beta.srm', romId: 2, id: 3, time: 100),
    ];
    connection.inventory.loadRom = (id) async => RommRom.fromJson({
      'id': id,
      'name': id == 1 ? 'Alpha Quest' : 'Beta Saga',
      'platform_slug': id == 1 ? 'gba' : 'genesis-slash-megadrive',
      if (id == 1) 'platform_name': 'Game Boy Advance',
    });
    await pumpTab(tester);
    // RomM's name for the platform, not its slug.
    expect(find.text('Game Boy Advance'), findsWidgets);
    expect(find.text('GBA'), findsNothing);
    // Without one, the slug is all there is to show.
    expect(find.text('GENESIS-SLASH-MEGADRIVE'), findsOneWidget);
    // Counts come from the translated templates, in both forms.
    expect(find.text('1 save file'), findsWidgets);
    expect(find.text('2 save states'), findsWidgets);
    expect(find.text('Saves 1'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('L2/R2 cycle the filters without moving focus', (tester) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    void expectShowing({required bool saves, required bool states}) {
      expect(find.text('Game.srm'), saves ? findsOneWidget : findsNothing);
      expect(find.text('Game.state'), states ? findsOneWidget : findsNothing);
    }

    await press(tester, LogicalKeyboardKey.arrowDown); // games
    await pull(tester, 'axis_rtrigger');
    expectShowing(saves: true, states: false);
    // Still in the games list: no filter took focus.
    for (final i in [0, 1, 2]) {
      expect(filterFocused(tester, i), isFalse);
    }
    await pull(tester, 'axis_rtrigger');
    expectShowing(saves: false, states: true);
    await pull(tester, 'axis_rtrigger'); // wraps to All
    expectShowing(saves: true, states: true);
    await pull(tester, 'axis_ltrigger'); // and back round to States
    expectShowing(saves: false, states: true);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a trigger pull and a button press close together both act', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    await press(tester, LogicalKeyboardKey.arrowDown); // games
    // Makes the pad the active one, so the events below arrive in order.
    await send(tester, 'axis_rtrigger', 0);
    await tester.pumpAndSettle();
    await pastGrace(tester);
    // All inside the face buttons' debounce of each other. A acts on its
    // release here, as on desktop, after the pull.
    await send(tester, 'KEYCODE_BUTTON_A', 0, type: 'button'); // ACTION_DOWN
    await send(tester, 'axis_rtrigger', 1); // Saves
    await send(tester, 'KEYCODE_BUTTON_A', 1, type: 'button'); // files
    await tester.pumpAndSettle();
    expect(find.text('Game.state'), findsNothing);
    expect(glows(tester, 'save-file-false-1'), isTrue);
    expect(tester.takeException(), isNull);
  });

  for (final keepSelected in [false, true]) {
    testWidgets(
      'files navigate before a filtered frame (kept: $keepSelected)',
      (tester) async {
        await manager.setActive('romm', persist: (_) async {});
        connection.inventory.load = () async => [
          inventoryAsset('Alpha-1', state: keepSelected, time: 400),
          inventoryAsset('Alpha-2', state: keepSelected, id: 2, time: 300),
          inventoryAsset(
            'Beta-1',
            state: !keepSelected,
            romId: 2,
            id: 3,
            time: 200,
          ),
          inventoryAsset(
            'Beta-2',
            state: !keepSelected,
            romId: 2,
            id: 4,
            time: 100,
          ),
        ];
        await pumpTab(tester);
        await press(tester, LogicalKeyboardKey.arrowDown); // games
        await press(tester, LogicalKeyboardKey.arrowDown); // Beta, index 1
        await press(tester, LogicalKeyboardKey.arrowRight); // files

        await pull(tester, 'axis_rtrigger', settle: false); // only saves remain
        // No frame reconciles the cursor between R2 and the next D-pad event.
        advanceGamepadClock(const Duration(milliseconds: 200));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        expect(tester.takeException(), isNull);
        await tester.pumpAndSettle();
        expect(
          glows(tester, 'save-file-false-${keepSelected ? 4 : 2}'),
          isTrue,
        );
      },
    );
  }

  for (final remainingGame in [0, 1, 2]) {
    testWidgets(
      'files navigate before a sweep refresh frame (game: $remainingGame)',
      (tester) async {
        await manager.setActive('romm', persist: (_) async {});
        final assets = [
          inventoryAsset('Alpha-1.srm', time: 400),
          inventoryAsset('Alpha-2.srm', id: 2, time: 300),
          inventoryAsset('Beta-1.srm', romId: 2, id: 3, time: 200),
          inventoryAsset('Beta-2.srm', romId: 2, id: 4, time: 100),
        ];
        connection.inventory.load = () async => assets.toList();
        await pumpTab(tester);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.arrowRight);
        final run = Completer<SyncResult>();
        romm.runningSweep.value = run.future;
        connection.inventory.load = () async =>
            assets.where((a) => a.romId == remainingGame).toList();
        run.complete(SyncResult.ok());
        romm.runningSweep.value = null;
        await tester.idle(); // apply the inventory response, without a frame
        expect(connection.inventory.calls, 2);
        await pastGrace(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        expect(tester.takeException(), isNull);
        await tester.pumpAndSettle();
        if (remainingGame == 0) {
          expect(filterFocused(tester, 0), isTrue);
        } else {
          expect(glows(tester, 'save-file-false-${remainingGame * 2}'), isTrue);
        }
      },
    );
  }

  for (final key in [LogicalKeyboardKey.enter, LogicalKeyboardKey.arrowLeft]) {
    testWidgets('a press that finds the panes emptied only reaches the filters '
        '(${key.keyLabel})', (tester) async {
      await manager.setActive('romm', persist: (_) async {});
      await pumpTab(tester);
      await press(tester, LogicalKeyboardKey.arrowRight); // Saves, unapplied
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.arrowRight); // files
      final listing = connection.inventory.load;
      final run = Completer<SyncResult>();
      romm.runningSweep.value = run.future;
      connection.inventory.load = () async => [];
      run.complete(SyncResult.ok());
      romm.runningSweep.value = null;
      await tester.idle(); // apply the empty inventory, without a frame
      advanceGamepadClock(const Duration(milliseconds: 180));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 180)),
      );
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
      // Neither applied the focused filter nor moved along the filters.
      expect(filterFocused(tester, 1), isTrue);
      connection.inventory.load = listing;
      await tester.tap(find.byKey(const ValueKey('save-refresh')));
      await tester.pumpAndSettle();
      expect(find.text('Game.srm'), findsOneWidget);
      expect(find.text('Game.state'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('Y retries uploads, but the cursor never lands on the buttons', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    // Right stops at the last filter instead of running on into the actions.
    for (var i = 0; i < 4; i++) {
      await press(tester, LogicalKeyboardKey.arrowRight);
    }
    expect(filterFocused(tester, 2), isTrue);
    await press(tester, LogicalKeyboardKey.enter);
    expect(find.text('Game.srm'), findsNothing);
    expect(romm.calls, 0);
    await press(tester, LogicalKeyboardKey.keyY);
    expect(romm.calls, 1);
  });

  // NEO-220 (#782): the folders were only reachable from the NeoSync
  // dashboard, which needs a NeoSync account; RomM users couldn't set one.
  testWidgets('Start opens Standalone save folders without a NeoSync '
      'sign-in, and B comes back', (tester) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    expect(find.byType(CustomSaveFoldersView), findsNothing);

    await press(tester, LogicalKeyboardKey.escape);
    expect(find.byType(CustomSaveFoldersView), findsOneWidget);
    expect(find.byType(RommSavesContent), findsOneWidget);
    // The folders view has the controller: Y opens its configure dialogue,
    // not the list's upload retry.
    await press(tester, LogicalKeyboardKey.keyY);
    expect(find.byType(CustomSaveFoldersDialog), findsOneWidget);
    expect(romm.calls, 0);

    await press(tester, LogicalKeyboardKey.backspace);
    expect(find.byType(CustomSaveFoldersDialog), findsNothing);
    expect(find.byType(CustomSaveFoldersView), findsOneWidget);
    await press(tester, LogicalKeyboardKey.backspace);
    expect(find.byType(CustomSaveFoldersView), findsNothing);
    // The list has the controller back.
    await press(tester, LogicalKeyboardKey.keyY);
    expect(romm.calls, 1);
  });

  testWidgets('a folder configured there goes up to RomM, not NeoSync', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    await press(tester, LogicalKeyboardKey.escape);
    final view = tester.widget<CustomSaveFoldersView>(
      find.byType(CustomSaveFoldersView),
    );
    expect(view.onConfigured, isNotNull, reason: 'no NeoSync upload');

    await view.onConfigured!('ps2', 'ps2.xyz.aethersx2', '/saves/memcards');
    await tester.pumpAndSettle();

    expect(romm.calls, 1);
    expect(notified(), contains('Uploading saves from memcards...'));
  });

  // A sweep already running may have passed the new folder's system.
  testWidgets('a folder configured during a sweep goes up after it', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    await press(tester, LogicalKeyboardKey.escape);
    final view = tester.widget<CustomSaveFoldersView>(
      find.byType(CustomSaveFoldersView),
    );
    final sweep = Completer<SyncResult>();
    romm.runningSweep.value = sweep.future;
    await tester.pump();

    var done = false;
    unawaited(
      view.onConfigured!('ps2', 'ps2.xyz.aethersx2', '/saves/memcards').then(
        (_) => done = true,
      ),
    );
    await tester.pump();
    expect(romm.calls, 0, reason: 'waits for the running sweep');
    expect(done, isFalse);

    sweep.complete(SyncResult.ok());
    romm.runningSweep.value = null;
    await tester.pumpAndSettle();
    expect(romm.calls, 1);
    expect(done, isTrue);
  });

  testWidgets('the footer offers Standalone save folders', (tester) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    final control = find.byKey(const ValueKey('save-standalone-folders'));
    expect(control, findsOneWidget);
    // One word on the button; the full name is for tooltips and screen
    // readers.
    expect(
      find.descendant(of: control, matching: find.text('Standalone')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: control,
        matching: find.text('Standalone Save Folders'),
      ),
      findsNothing,
    );
    expect(find.byTooltip('Standalone Save Folders'), findsOneWidget);

    await tester.tap(control);
    await tester.pumpAndSettle();
    expect(find.byType(CustomSaveFoldersView), findsOneWidget);
  });

  testWidgets('a focused file is deleted from RomM only once confirmed', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    // Saves and states share id 1 here; only the state may go.
    await tester.tap(find.byKey(const ValueKey('save-file-true-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('save-delete')));
    await tester.pumpAndSettle();
    expect(find.text('Delete from RomM'), findsOneWidget);
    // AlertDialog itself fills the route; its first Material is the panel.
    final panel = tester.getRect(
      find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Material),
          )
          .first,
    );
    // The long confirmation wraps rather than spanning the screen.
    expect(panel.width, lessThan(640));
    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(connection.inventory.deleted, isEmpty);
    expect(find.text('Game.state'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('save-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(connection.inventory.deleted, ['state:1']);
    expect(find.text('Game.state'), findsNothing);
    expect(find.text('Game.srm'), findsOneWidget);
    expect(romm.calls, 0);
    expect(tester.takeException(), isNull);
  });

  for (final duringSweep in [false, true]) {
    testWidgets(
      'confirmation waits for background work (sweep: $duringSweep)',
      (tester) async {
        await manager.setActive('romm', persist: (_) async {});
        await pumpTab(tester);
        await tester.tap(find.byKey(const ValueKey('save-file-true-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('save-delete')));
        await tester.pumpAndSettle();

        final run = Completer<SyncResult>();
        final listing = Completer<List<RommAsset>>();
        connection.inventory.load = () => listing.future;
        romm.runningSweep.value = run.future;
        if (!duringSweep) {
          run.complete(SyncResult.ok());
          romm.runningSweep.value = null;
          await tester.idle();
          expect(connection.inventory.calls, 2);
        }
        await tester.tap(find.widgetWithText(ElevatedButton, 'Delete'));
        await tester.pump();
        expect(connection.inventory.deleteRequests, isEmpty);
        expect(notified(), isEmpty);

        if (duringSweep) {
          run.complete(SyncResult.ok());
          romm.runningSweep.value = null;
          await tester.idle();
        }
        expect(connection.inventory.calls, 2);
        expect(connection.inventory.deleteRequests, isEmpty);
        listing.complete([
          inventoryAsset('Game.srm'),
          inventoryAsset('Game.state', state: true),
          inventoryAsset('Uploaded.srm', id: 2),
        ]);
        await tester.pumpAndSettle();
        expect(connection.inventory.deleteRequests, ['state:1']);
        expect(find.text('Game.state'), findsNothing);
        expect(find.text('Uploaded.srm'), findsOneWidget);
        expect(notified(), ['Deleted from RomM.']);
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final disconnect in [false, true]) {
    testWidgets('closing the RomM saves reports a delete still queued '
        '(disconnect: $disconnect)', (tester) async {
      await manager.setActive('romm', persist: (_) async {});
      await pumpTab(tester);
      await tester.tap(find.byKey(const ValueKey('save-file-true-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('save-delete')));
      await tester.pumpAndSettle();
      final run = Completer<SyncResult>();
      romm.runningSweep.value = run.future;
      await tester.tap(find.widgetWithText(ElevatedButton, 'Delete'));
      await tester.pump();
      expect(notified(), isEmpty);

      // Either replaces the RomM saves, as leaving the tab does.
      if (disconnect) {
        connection.disconnectForTest();
      } else {
        await manager.setActive('neosync', persist: (_) async {});
      }
      await tester.pump();
      expect(find.byType(RommSavesContent), findsNothing);
      expect(notified(), [AppLocale.en[AppLocale.rommDeleteNotSent]]);

      run.complete(SyncResult.ok());
      romm.runningSweep.value = null;
      await tester.pumpAndSettle();
      expect(connection.inventory.deleteRequests, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final (filter, deleted, body) in [
    (
      0,
      ['save:1', 'state:1'],
      '1 save file and 1 save state for Alpha Quest will be permanently '
          'deleted from your RomM server. Copies on your devices are kept, and '
          'any device that still syncs this game will upload its copies again.',
    ),
    (
      1,
      ['save:1'],
      '1 save file for Alpha Quest will be permanently deleted from your RomM '
          'server. Copies on your devices are kept, and any device that still '
          'syncs this game will upload its copies again.\n\n'
          "This game's save states stay on RomM.",
    ),
    (
      2,
      ['state:1'],
      '1 save state for Alpha Quest will be permanently deleted from your RomM '
          'server. Copies on your devices are kept, and any device that still '
          'syncs this game will upload its copies again.\n\n'
          "This game's save files stay on RomM.",
    ),
  ]) {
    testWidgets('a focused game deletes what filter $filter shows', (
      tester,
    ) async {
      await manager.setActive('romm', persist: (_) async {});
      connection.inventory.loadRom = (id) async => RommRom.fromJson({
        'id': id,
        'name': id == 1 ? 'Alpha Quest' : 'Beta Saga',
      });
      connection.inventory.load = () async => [
        inventoryAsset('Alpha.srm', time: 300),
        inventoryAsset('Alpha.state', state: true, time: 200),
        inventoryAsset('Beta.srm', romId: 2, id: 2, time: 100),
        inventoryAsset('Beta.state', state: true, romId: 2, id: 2, time: 0),
      ];
      await pumpTab(tester);
      await tester.tap(find.byKey(ValueKey('save-filter-$filter')));
      await tester.pumpAndSettle();
      final delete = find.byKey(const ValueKey('save-delete'));
      bool offered() => tester
          .widget<Visibility>(
            find.ancestor(of: delete, matching: find.byType(Visibility)).first,
          )
          .visible;
      expect(offered(), isFalse);
      await press(tester, LogicalKeyboardKey.arrowDown); // games
      expect(glows(tester, 'save-game-rom:1'), isTrue);
      expect(offered(), isTrue);

      await tester.tap(delete);
      await tester.pumpAndSettle();
      expect(find.text(body), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
      await tester.pumpAndSettle();
      expect(connection.inventory.deleted, isEmpty);

      await tester.tap(delete);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(ElevatedButton, 'Delete'));
      await tester.pumpAndSettle();
      expect(connection.inventory.deleted, deleted);
      expect(notified(), ['Deleted from RomM.']);
      // The game left the list; the cursor stays in it, on the next game.
      expect(find.byKey(const ValueKey('save-game-rom:1')), findsNothing);
      expect(glows(tester, 'save-game-rom:2'), isTrue);
      expect(offered(), isTrue);
      expect(romm.calls, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('the game header scrolls away with a long list of files', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.inventory.load = () async => [
      for (var i = 0; i < 12; i++)
        inventoryAsset('Game-$i.srm', id: i, time: 100 - i),
    ];
    await pumpTab(tester);
    Rect card() => tester.getRect(find.byKey(const ValueKey('save-details')));
    // Scrolled out of view, the header counts as offstage.
    Rect header() => tester.getRect(
      find.byKey(const ValueKey('save-header'), skipOffstage: false),
    );
    expect(header().top, greaterThan(card().top));
    await press(tester, LogicalKeyboardKey.arrowDown); // games
    await press(tester, LogicalKeyboardKey.arrowRight); // files
    for (var i = 0; i < 12; i++) {
      if (i > 0) await press(tester, LogicalKeyboardKey.arrowDown);
      // Below the header or not, each file the cursor reaches is wholly shown.
      final row = tester.getRect(find.byKey(ValueKey('save-file-false-$i')));
      expect(row.top, greaterThanOrEqualTo(card().top), reason: 'file $i');
      expect(row.bottom, lessThanOrEqualTo(card().bottom), reason: 'file $i');
    }
    expect(header().bottom, lessThanOrEqualTo(card().top));
    for (var i = 0; i < 11; i++) {
      await press(tester, LogicalKeyboardKey.arrowUp);
    }
    // The first file brings the header back with it.
    expect(header().top, greaterThan(card().top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('the first file stays visible below a tall header', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.inventory.loadRom = (id) async => RommRom.fromJson({
      'id': id,
      'name': 'A Long Game Title That Wraps Onto Two Lines',
      'platform_slug': 'snes',
    });
    connection.inventory.load = () async => [
      for (var i = 0; i < 12; i++)
        inventoryAsset('Game-$i.srm', id: i, time: 100 - i, state: i.isOdd),
    ];
    await pumpTab(tester, size: const Size(640, 480), textScale: 2);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.arrowRight);
    await press(tester, LogicalKeyboardKey.arrowDown);
    await press(tester, LogicalKeyboardKey.arrowUp);
    final card = tester.getRect(find.byKey(const ValueKey('save-details')));
    final row = tester.getRect(find.byKey(const ValueKey('save-file-false-0')));
    expect(row.top, greaterThanOrEqualTo(card.top));
    expect(row.bottom, lessThanOrEqualTo(card.bottom));
    expect(tester.takeException(), isNull);
  });

  test('no language makes the folders label wider than the English one', () {
    // The test above fits the footer at 640x480 with 2x text using the English
    // label. The test font draws every glyph one em wide, so a label with no
    // more characters is no wider there; on a device Latin glyphs are
    // narrower than that and CJK ones about the same.
    final budget =
        (AppLocale.en[AppLocale.customSaveFoldersShort] as String).length;
    for (final (code, map) in [
      ('de', AppLocale.de),
      ('es', AppLocale.es),
      ('fr', AppLocale.fr),
      ('id', AppLocale.id),
      ('it', AppLocale.it),
      ('ja', AppLocale.ja),
      ('ko', AppLocale.ko),
      ('pt', AppLocale.pt),
      ('ru', AppLocale.ru),
      ('zh', AppLocale.zh),
      ('zh_Hant', AppLocale.zhHant),
    ]) {
      final label = map[AppLocale.customSaveFoldersShort] as String;
      expect(label.length, lessThanOrEqualTo(budget), reason: '$code: $label');
    }
  });

  testWidgets('file rows hide the glow beneath them, as game cards do', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    // The glow is a shadow under the box. Through a translucent fill it lit
    // the whole row, and outlasted the fade as the cursor moved on.
    void expectOpaque() {
      for (final key in [
        'save-game-rom:1',
        'save-file-false-1',
        'save-file-true-1',
      ]) {
        final box = find.byKey(ValueKey(key));
        final decoration =
            tester.widget<AnimatedContainer>(box).decoration! as BoxDecoration;
        expect(decoration.color!.a, 1, reason: key);
      }
    }

    expectOpaque();
    await press(tester, LogicalKeyboardKey.arrowDown); // games
    await press(tester, LogicalKeyboardKey.arrowRight); // files
    expect(glows(tester, 'save-file-false-1'), isTrue);
    expectOpaque();
  });

  testWidgets('the glow follows controller focus across the screen', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    // Focus opens on the selected All filter.
    expect(filterFocused(tester, 0), isTrue);
    expect(filterFocused(tester, 1), isFalse);
    await press(tester, LogicalKeyboardKey.arrowRight);
    expect(filterFocused(tester, 0), isFalse);
    expect(filterFocused(tester, 1), isTrue);
    await press(tester, LogicalKeyboardKey.arrowDown); // games
    expect(filterFocused(tester, 1), isFalse);
    expect(glows(tester, 'save-game-rom:1'), isTrue);
    await press(tester, LogicalKeyboardKey.arrowRight); // files
    // The game keeps its selection, but only the focused file glows.
    expect(glows(tester, 'save-game-rom:1'), isFalse);
    expect(glows(tester, 'save-file-false-1'), isTrue);
    expect(glows(tester, 'save-file-true-1'), isFalse);
  });

  testWidgets('refresh and retry sit bottom right and the panes start level', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    final details = tester.getRect(find.byKey(const ValueKey('save-details')));
    final refresh = tester.getRect(find.byKey(const ValueKey('save-refresh')));
    final retry = tester.getRect(
      find.byKey(const ValueKey('save-retry-uploads')),
    );
    expect(refresh.top, greaterThan(details.bottom));
    expect(retry.center.dy, refresh.center.dy);
    expect(retry.left, greaterThan(refresh.right));
    expect(retry.right, moreOrLessEquals(details.right));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('save-game-rom:1'))).dy,
      tester.getTopLeft(find.byKey(const ValueKey('save-details'))).dy,
    );
    expect(tester.takeException(), isNull);
  });

  for (final size in [
    const Size(640, 480),
    const Size(960, 540),
    const Size(1567, 881),
  ]) {
    testWidgets('game library fits $size with long filenames and large text', (
      tester,
    ) async {
      await manager.setActive('romm', persist: (_) async {});
      connection.inventory.loadRom = (id) async => RommRom.fromJson({
        'id': id,
        'name': id == 1 ? 'Super Mario Advance' : 'Crash Bandicoot',
        'platform_slug': id == 1 ? 'gba' : 'psx',
        'platform_name': id == 1
            ? 'Game Boy Advance'
            : 'PlayStation (Sony Computer Entertainment)',
      });
      connection.inventory.load = () async => [
        inventoryAsset(
          'Super Mario Advance (USA, Europe).state.auto',
          state: true,
          time: 200,
        ),
        inventoryAsset(
          'Super Mario Advance (USA, Europe) [2026-10-02_17-55-08].srm',
          time: 150,
        ),
        inventoryAsset(
          'Crash Bandicoot (USA).state.auto',
          state: true,
          romId: 2,
          id: 2,
          time: 100,
        ),
      ];
      await pumpTab(tester, size: size, textScale: 1.5);
      expect(tester.takeException(), isNull);
      expect(find.text('Super Mario Advance'), findsWidgets);
      final secondGame = find.byKey(const ValueKey('save-game-rom:2'));
      await tester.scrollUntilVisible(
        secondGame,
        80,
        scrollable: find.descendant(
          of: find.byType(ListView).first,
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(secondGame);
      await tester.pumpAndSettle();
      expect(find.text('Crash Bandicoot (USA).state.auto'), findsOneWidget);
      expect(
        find.text('Super Mario Advance (USA, Europe).state.auto'),
        findsNothing,
      );
      expect(connection.inventory.detailCalls, unorderedEquals([1, 2]));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'controller moves between games and scrolls every save into view',
    (tester) async {
      await manager.setActive('romm', persist: (_) async {});
      connection.inventory.load = () async => [
        for (var i = 0; i < 12; i++)
          inventoryAsset('Game-$i.srm', id: i, time: 100 - i),
        inventoryAsset('Other.srm', romId: 2, id: 20),
      ];
      await pumpTab(tester);
      await press(tester, LogicalKeyboardKey.arrowDown); // games
      await press(tester, LogicalKeyboardKey.arrowRight); // files
      for (var i = 0; i < 11; i++) {
        await press(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(find.text('Game-11.srm').hitTestable(), findsOneWidget);
      await press(tester, LogicalKeyboardKey.backspace); // back to the games
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(find.text('Other.srm'), findsOneWidget);
      expect(romm.calls, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a filter change keeps the selected game in view', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    // Sixty games with a save each, newest first. Every third has a state
    // too, so States keeps game 30 but moves it up from 31st to 11th of 20,
    // well clear of both ends of either list.
    connection.inventory.load = () async => [
      for (var i = 0; i < 60; i++) ...[
        inventoryAsset('Game-$i.srm', id: i, romId: 100 + i, time: 99 - i),
        if (i % 3 == 0)
          inventoryAsset(
            'Game-$i.state',
            state: true,
            id: i,
            romId: 100 + i,
            time: 99 - i,
          ),
      ],
    ];
    await pumpTab(tester);
    final card = find.byKey(const ValueKey('save-game-rom:130'));
    bool inView() {
      if (card.evaluate().isEmpty) return false;
      final list = tester.getRect(
        find.ancestor(of: card, matching: find.byType(Scrollable)).first,
      );
      final rect = tester.getRect(card);
      return rect.top >= list.top && rect.bottom <= list.bottom;
    }

    await press(tester, LogicalKeyboardKey.arrowDown); // games
    for (var i = 0; i < 30; i++) {
      await press(tester, LogicalKeyboardKey.arrowDown);
    }
    expect(inView(), isTrue);

    // From the files, which keep focus.
    await press(tester, LogicalKeyboardKey.arrowRight);
    await pull(tester, 'axis_ltrigger'); // wraps back to States
    expect(find.text('Game-30.srm'), findsNothing);
    expect(glows(tester, 'save-file-true-30'), isTrue);
    expect(inView(), isTrue, reason: 'its files are the ones on screen');

    // From the game list, back to All, which moves it down again.
    await press(tester, LogicalKeyboardKey.arrowLeft);
    await pull(tester, 'axis_rtrigger');
    expect(find.text('Game-30.srm'), findsOneWidget);
    expect(inView(), isTrue);

    // Already in view in the first frame of the shorter list, not only once
    // a later frame has scrolled to it.
    await pastGrace(tester);
    await send(tester, 'axis_ltrigger', 1);
    var frames = 0;
    while (find.text('Game-30.srm').evaluate().isNotEmpty) {
      expect(++frames, lessThan(5), reason: 'States never applied');
      await tester.pump();
    }
    expect(inView(), isTrue);
    await send(tester, 'axis_ltrigger', 0);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('a refresh listing a newer file keeps the cursor on its file', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.inventory.load = () async => [
      inventoryAsset('Game-1.srm', time: 100),
      inventoryAsset('Game-2.srm', id: 2, time: 50),
    ];
    await pumpTab(tester);
    await press(tester, LogicalKeyboardKey.arrowDown); // games
    await press(tester, LogicalKeyboardKey.arrowRight); // files, Game-1 first
    expect(glows(tester, 'save-file-false-1'), isTrue);

    // A sweep uploads a newer save, which its refresh lists first.
    final run = Completer<SyncResult>();
    romm.runningSweep.value = run.future;
    connection.inventory.load = () async => [
      inventoryAsset('Game-3.srm', id: 3, time: 200),
      inventoryAsset('Game-1.srm', time: 100),
      inventoryAsset('Game-2.srm', id: 2, time: 50),
    ];
    run.complete(SyncResult.ok());
    romm.runningSweep.value = null;
    await tester.pumpAndSettle();
    expect(find.text('Game-3.srm'), findsOneWidget);
    expect(glows(tester, 'save-file-false-1'), isTrue);
    expect(glows(tester, 'save-file-false-3'), isFalse);

    // So the delete is the file the user was on.
    await tester.tap(find.byKey(const ValueKey('save-delete')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Delete'));
    await tester.pumpAndSettle();
    expect(connection.inventory.deleted, ['save:1']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed refresh keeps the selected game and files visible', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    await pumpTab(tester);
    connection.inventory.load = () async => throw StateError('offline');
    await tester.tap(find.byKey(const ValueKey('save-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('Game.srm'), findsOneWidget);
    expect(find.text('Game.state'), findsOneWidget);
    // The list stays up, so the failure is reported in a notification.
    expect(find.text('Failed to refresh cloud storage'), findsNothing);
    expect(notified(), ['Failed to refresh cloud storage']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a failed first load says so once, in the empty state', (
    tester,
  ) async {
    await manager.setActive('romm', persist: (_) async {});
    connection.inventory.load = () async => throw StateError('offline');
    await pumpTab(tester);
    expect(find.text('Failed to refresh cloud storage'), findsOneWidget);
    expect(notified(), isEmpty);
    // A manual refresh that fails again still shows nothing extra.
    await tester.tap(find.byKey(const ValueKey('save-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('Failed to refresh cloud storage'), findsOneWidget);
    expect(notified(), isEmpty);
  });
}
