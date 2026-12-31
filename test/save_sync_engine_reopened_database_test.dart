import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/config_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/neo_assets_provider.dart';
import 'package:neostation/providers/sqlite_config_provider.dart';
import 'package:neostation/providers/theme_provider.dart';
import 'package:neostation/services/config_service.dart';
import 'package:neostation/services/save_sync_engine_switch.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/widgets/permission_check_wrapper.dart';
import 'package:neostation/widgets/setup_wizard.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

import 'database_test_helper.dart';
import 'support/plugin_channel_mocks.dart';

// NEO-375: the save sync engine's switch is read again when setup finishes, as
// no restart follows. On Android a reinstall loses the preferences, and the
// switch with them, while a data folder kept elsewhere survives with the
// engine's record; the setup wizard then opens it. Only the folder setup
// finishes with counts: the switch can't be undone.

Future<DatabaseAdapter> _database({required bool engineHasRun}) async {
  final adapter = DatabaseAdapter(sqlite.sqlite3.openInMemory());
  addTearDown(adapter.rawDb.close);
  await DatabaseTestHelper().createMinimalSchema(adapter);
  if (engineHasRun) {
    await adapter.insert('app_sync_items', {
      'id': 1,
      'path': '/saves/Game.srm',
      'path_key': '/saves/Game.srm',
    });
    await adapter.insert('app_sync_remotes', {
      'item_id': 1,
      'provider': 'romm',
      'scope': '',
      'state': 'synced',
    });
  }
  return adapter;
}

/// Opens the next of [databases] each time it is (re)initialised, and says
/// whether it opened.
class _FakeConfig extends SqliteConfigProvider {
  _FakeConfig(this.databases);

  final List<(DatabaseAdapter, {bool opens})> databases;
  bool _opened = false;

  /// How many databases were asked for.
  int asked = 0;

  /// Whether the database says setup was finished before.
  bool setUp = false;

  @override
  ConfigModel get config =>
      setUp ? super.config.copyWith(setupCompleted: true) : super.config;

  @override
  bool get databaseOpened => _opened;

  @override
  bool get initialized => false;

  @override
  Future<void> initialize() async {
    final (database, :opens) = databases[asked++];
    SqliteService.setTestingDatabase(database);
    _opened = opens;
  }

  @override
  Future<void> reinitialize() => initialize();
}

class _FakeNeoAssets extends NeoAssetsProvider {
  @override
  Future<void> reinitialize() async {}
}

class _FakeFiles extends FileProvider {
  /// The last thing the wizard does after a change of folder.
  int reinitialised = 0;

  @override
  Future<void> reinitialize() async => reinitialised++;
}

class _FakePicker extends FilePickerPlatform {
  _FakePicker(this.folder);

  final String folder;

  @override
  Future<String?> getDirectoryPath({
    String? dialogTitle,
    String? initialDirectory,
    AndroidOptions androidOptions = const AndroidOptions(),
    WindowsOptions windowsOptions = const WindowsOptions(),
    LinuxOptions linuxOptions = const LinuxOptions(),
    WebOptions webOptions = const WebOptions(),
  }) async => folder;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late _FakeFiles files;
  late DatabaseAdapter withEngine;
  late DatabaseAdapter without;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    SfxService().setEnabled(false);
    installDefaultPluginMocks();
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    root = Directory.systemTemp.createTempSync('engine_wizard_');
    ConfigService.setDefaultUserDataPathForTesting(root.path);
    SaveSyncEngineSwitch.instance = SaveSyncEngineSwitch();
    withEngine = await _database(engineHasRun: true);
    without = await _database(engineHasRun: false);
    SqliteService.setTestingDatabase(without);
    files = _FakeFiles();
  });

  tearDown(() {
    ConfigService.setDefaultUserDataPathForTesting(null);
    ConfigService.resetStorageAvailability();
    SaveSyncEngineSwitch.instance = SaveSyncEngineSwitch();
    root.deleteSync(recursive: true);
  });

  Future<void> pump(
    WidgetTester tester,
    SqliteConfigProvider config,
    Widget home,
  ) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final theme = await tester.runAsync(ThemeProvider.create);
    await tester.pumpWidget(
      ScreenUtilInit(
        designSize: const Size(640, 480),
        builder: (context, _) => MultiProvider(
          providers: [
            ChangeNotifierProvider<ThemeProvider>.value(value: theme!),
            ChangeNotifierProvider<SqliteConfigProvider>.value(value: config),
            ChangeNotifierProvider<NeoAssetsProvider>(
              create: (_) => _FakeNeoAssets(),
            ),
            ChangeNotifierProvider<FileProvider>.value(value: files),
          ],
          child: MaterialApp(
            localizationsDelegates:
                FlutterLocalization.instance.localizationsDelegates,
            supportedLocales: FlutterLocalization.instance.supportedLocales,
            home: home,
          ),
        ),
      ),
    );
  }

  /// Runs real file access and frames until [done], half a minute at most (a
  /// loaded machine needs more than a moment).
  Future<void> settle(WidgetTester tester, bool Function() done) async {
    final waited = Stopwatch()..start();
    while (!done() && waited.elapsed < const Duration(seconds: 30)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(done(), isTrue);
  }

  /// Shows the setup as the app does, with [config] as its database, and waits
  /// for the wizard.
  Future<void> showWizard(WidgetTester tester, _FakeConfig config) async {
    await pump(tester, config, const PermissionCheckWrapper(child: SizedBox()));
    await settle(tester, () => find.byType(SetupWizard).evaluate().isNotEmpty);
  }

  /// Picks [name] on the wizard's step for the data folder.
  Future<void> pickFolder(WidgetTester tester, String name) async {
    final original = FilePickerPlatform.instance;
    final folder = Directory('${root.path}/$name')..createSync();
    FilePickerPlatform.instance = _FakePicker(folder.path);
    addTearDown(() => FilePickerPlatform.instance = original);
    final before = files.reinitialised;
    await tester.tap(find.text(AppLocale.en[AppLocale.selectUserDataFolder]));
    await settle(tester, () => files.reinitialised == before + 1);
    await tester.pump(const Duration(seconds: 1));
  }

  /// Walks to the data folder's step.
  Future<void> toFolderStep(WidgetTester tester) async {
    for (final button in [AppLocale.wizardStartSetup, AppLocale.next]) {
      await tester.tap(find.text(AppLocale.en[button]));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
    }
  }

  /// What the wizard's own finish calls.
  Future<void> finish(WidgetTester tester) => tester.runAsync(
    tester.widget<SetupWizard>(find.byType(SetupWizard)).onComplete,
  );

  testWidgets('a data folder with the engine\'s record turns the switch on '
      'once the wizard finishes, not before', (tester) async {
    final config = _FakeConfig([
      (without, opens: true),
      (withEngine, opens: true),
    ]);
    await showWizard(tester, config);
    await toFolderStep(tester);
    await pickFolder(tester, 'old');
    expect(config.asked, 2);
    expect(SaveSyncEngineSwitch.instance.isOn, isFalse);
    await finish(tester);
    expect(SaveSyncEngineSwitch.instance.isOn, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a data folder with the engine\'s record that is then changed '
      'for another leaves the switch off', (tester) async {
    final config = _FakeConfig([
      (without, opens: true),
      (withEngine, opens: true),
      (without, opens: true),
    ]);
    await showWizard(tester, config);
    await toFolderStep(tester);
    await pickFolder(tester, 'old');
    await pickFolder(tester, 'new');
    expect(config.asked, 3);
    await finish(tester);
    expect(SaveSyncEngineSwitch.instance.isOn, isFalse);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('save_sync_engine_on'), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a setup that could not be saved leaves the switch off', (
    tester,
  ) async {
    final config = _FakeConfig([(withEngine, opens: true)]);
    await showWizard(tester, config);
    // Only now: the wizard saves the language as it opens.
    await withEngine.execute(
      'CREATE TRIGGER fail_config_save BEFORE UPDATE ON user_config '
      "BEGIN SELECT RAISE(ABORT, 'disk failure'); END",
    );
    Object? failure;
    await tester.runAsync(() async {
      try {
        await tester.widget<SetupWizard>(find.byType(SetupWizard)).onComplete();
      } catch (e) {
        failure = e;
      }
    });
    expect(failure, isA<sqlite.SqliteException>());
    expect(SaveSyncEngineSwitch.instance.isOn, isFalse);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a database already set up that opens only after start-up is '
      'looked at then', (tester) async {
    final config = _FakeConfig([(withEngine, opens: true)])..setUp = true;
    await pump(tester, config, const PermissionCheckWrapper(child: SizedBox()));
    await settle(tester, () => SaveSyncEngineSwitch.instance.isOn);
    expect(config.asked, 1);
    expect(find.byType(SetupWizard), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
