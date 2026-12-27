import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/user.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/sqlite_database_provider.dart';
import 'package:neostation/repositories/game_repository.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/neo_sync_dialogs.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/save_list_view.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/utils/gamepad_translator.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'gamepad_test_clock.dart';

// Deleting a cloud save with "Also disable NeoSync" switched on looked the
// game up by its ROM filename in any system, while the save carries the name
// its upload sent: a scraped game was never found, and a same-named game of
// another system could be switched off instead.

/// Serves [saves] as the cloud listing and records each delete.
class _CloudService extends NeoSyncService {
  _CloudService(this.saves);

  @override
  Future<({List<NeoSyncSaveVersion>? versions, bool unsupported})>
  getSaveVersions(String fileId) async => (versions: null, unsupported: true);

  List<NeoSyncFile> saves;
  final deleted = <String>[];

  /// The nes game's cloud sync setting in the database as each delete was
  /// sent, so a test can tell the switch-off came first.
  final syncOnAtDelete = <bool>[];

  @override
  Future<Map<String, dynamic>> getFiles({NeoSyncFileFilter? filter}) async => {
    'success': true,
    'files': saves,
    'total': saves.length,
  };

  @override
  Future<Map<String, dynamic>> deleteFile(String fileId) async {
    syncOnAtDelete.add(
      await GameRepository.isCloudSyncEnabled('nes', 'alpha-quest-usa.nes'),
    );
    deleted.add(fileId);
    saves = saves.where((s) => s.id != fileId).toList();
    return {'success': true};
  }

  @override
  Future<Map<String, dynamic>> getQuota() async => {'success': false};
}

class _SignedIn extends AuthService {
  @override
  bool get isLoggedIn => true;

  @override
  User? get currentUser => User(
    id: 'player',
    username: 'player',
    email: 'player@example.com',
    plan: 'free',
    storageQuotaBytes: 0,
    storageUsedBytes: 0,
    emailVerified: true,
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  );

  @override
  Future<Map<String, dynamic>> getProfile() async => {'success': true};
}

NeoSyncFile _cloudSave(String gameName) => NeoSyncFile(
  id: 'save-1',
  fileName: 'alpha-quest-usa.srm',
  filePath: 'nestopia/alpha-quest-usa.srm',
  fileSize: 8192,
  gameName: gameName,
  uploadedAt: DateTime(2026),
  userId: 'player',
  systemName: 'nes',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dbHelper = DatabaseTestHelper();
  final notifications = GlobalNotificationService();

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    SfxService().setEnabled(false);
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
    resetGamepadClock();
    GamepadEventTranslator.debugOperatingSystem = 'android';
    notifications.dismiss();
    final db = await dbHelper.setUp();
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('snes', 'Super Nintendo', 'snes')",
    );
    await db.execute(
      "INSERT INTO app_systems (id, real_name, folder_name) VALUES ('nes', 'Nintendo', 'nes')",
    );
    // The same scraped title in two systems, both synced.
    for (final (system, filename) in [
      ('snes', 'alpha-quest-usa.sfc'),
      ('nes', 'alpha-quest-usa.nes'),
    ]) {
      await db.execute(
        'INSERT INTO user_roms (filename, rom_path, app_system_id, '
        'cloud_sync_enabled) VALUES (?, ?, ?, 1)',
        [filename, '/roms/$system/$filename', system],
      );
      await db.execute(
        'INSERT INTO user_screenscraper_metadata (app_system_id, filename, '
        "real_name) VALUES (?, ?, 'Alpha Quest')",
        [system, filename],
      );
    }
  });

  tearDown(() async {
    GamepadEventTranslator.debugOperatingSystem = null;
    restoreGamepadClock();
    notifications.dismiss();
    await dbHelper.tearDown();
  });

  Future<void> pressKey(WidgetTester tester, LogicalKeyboardKey key) async {
    // A navigator ignores input for a moment after it activates.
    advanceGamepadClock(const Duration(milliseconds: 600));
    await tester.pump();
    await tester.sendKeyEvent(key);
    await tester.pumpAndSettle();
  }

  /// Pumps the save list over [save]; with [library], under the library's
  /// cached games as the app provides them.
  Future<_CloudService> pumpSaveList(
    WidgetTester tester,
    NeoSyncFile save, {
    SqliteDatabaseProvider? library,
  }) async {
    final service = _CloudService([save]);
    final neoSync = NeoSyncProvider(service)..setAuthService(_SignedIn());
    await neoSync.loadOnlineFiles();
    final Widget list = ChangeNotifierProvider<NeoSyncProvider>.value(
      value: neoSync,
      child: Scaffold(body: SaveListView(onBack: () {})),
    );
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(1920, 1080)),
        child: ScreenUtilInit(
          designSize: const Size(1920, 1080),
          builder: (context, child) => MaterialApp(
            shortcuts: Map.of(WidgetsApp.defaultShortcuts)
              ..removeWhere((_, intent) => intent is DirectionalFocusIntent),
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: library == null
                ? list
                : ChangeNotifierProvider<SqliteDatabaseProvider>.value(
                    value: library,
                    child: list,
                  ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 200));
    return service;
  }

  /// Opens the delete prompt on the first save, switches "Also disable
  /// NeoSync" on and confirms.
  Future<void> deleteWithDisable(WidgetTester tester) async {
    await pressKey(tester, LogicalKeyboardKey.arrowDown); // the first save
    await pressKey(tester, LogicalKeyboardKey.enter); // its details
    await pressKey(tester, LogicalKeyboardKey.enter); // Delete, the only row
    expect(find.byType(DeleteCloudSaveDialog), findsOneWidget);
    await pressKey(tester, LogicalKeyboardKey.arrowUp); // the switch
    await pressKey(tester, LogicalKeyboardKey.enter); // on
    await pressKey(tester, LogicalKeyboardKey.arrowDown); // Delete
    await pressKey(tester, LogicalKeyboardKey.enter);
    expect(find.byType(DeleteCloudSaveDialog), findsNothing);
  }

  List<String> shown() =>
      notifications.notifier.value.map((n) => n.message).toList();

  Future<bool> syncOn(String system, String filename) =>
      GameRepository.isCloudSyncEnabled(system, filename);

  testWidgets("turns off only the save's game, in the save's system and in the "
      "library's cached games, before deleting the save", (tester) async {
    final library = SqliteDatabaseProvider();
    await library.loadGamesForSystem('snes');
    await library.loadGamesForSystem('nes');
    final service = await pumpSaveList(
      tester,
      _cloudSave('Alpha Quest'),
      library: library,
    );

    await deleteWithDisable(tester);

    expect(service.deleted, ['save-1']);
    expect(service.syncOnAtDelete, [false]);
    expect(await syncOn('nes', 'alpha-quest-usa.nes'), isFalse);
    expect(await syncOn('snes', 'alpha-quest-usa.sfc'), isTrue);
    bool? cached(String system) =>
        library.getGamesForSystem(system).single.cloudSyncEnabled;
    expect(cached('nes'), isFalse);
    expect(cached('snes'), isTrue);
    final failed = AppLocale.en[AppLocale.failedToDisableNeoSync];
    expect(shown(), isNot(contains(failed)));
    expect(shown(), contains(AppLocale.en[AppLocale.saveFileDeleted]));
  });

  testWidgets('says it failed, changes nothing and still deletes when no '
      'game matches', (tester) async {
    final service = await pumpSaveList(tester, _cloudSave('Gamma Force'));

    await deleteWithDisable(tester);

    expect(service.deleted, ['save-1']);
    expect(service.syncOnAtDelete, [true]);
    expect(await syncOn('nes', 'alpha-quest-usa.nes'), isTrue);
    expect(await syncOn('snes', 'alpha-quest-usa.sfc'), isTrue);
    expect(shown(), contains(AppLocale.en[AppLocale.failedToDisableNeoSync]));
    expect(shown(), contains(AppLocale.en[AppLocale.saveFileDeleted]));
  });
}
