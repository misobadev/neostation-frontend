import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/file_provider.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/screens/game_screen/game_settings_dialog/game_settings_manage_tab.dart';
import 'package:neostation/screens/settings_screen/new_settings_options/widgets/setting_row.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:neostation/sync/engine/game_pass_plan.dart';
import 'package:neostation/sync/engine/game_pass_run.dart';
import 'package:neostation/sync/engine/save_identity.dart';
import 'package:neostation/sync/engine/sync_decision.dart';
import 'package:neostation/sync/i_sync_provider.dart';
import 'package:neostation/sync/save_sync_status.dart';
import 'package:neostation/utils/game_sync_status_text.dart';
import 'package:neostation/widgets/neo_sync_status_icon.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// How a game's saves stand for the save sync engine: worked out from each
/// save, then shown as an icon and, in the game's settings, in words. Today's
/// sync must show what it always did.

final _identity = GameSaveIdentity(
  GameKey.stem('snes', 'Alpha'),
  SaveKind.save,
  '.srm',
);

SyncDecision _decided(
  SyncStatus status, {
  SyncAction action = SyncAction.none,
  SyncRecordState? state = SyncRecordState.synced,
}) => SyncDecision(
  syncCase: SyncCase.inSync,
  action: action,
  state: state,
  status: status,
);

SaveRunResult _ran(
  SaveRunOutcome outcome, {
  SyncStatus? before = SyncStatus.newerOnServer,
  List<SaveRunNote> notes = const [],
  bool notOnServer = false,
}) => SaveRunResult(
  identity: _identity,
  kind: SyncFileKind.save,
  outcome: outcome,
  notes: notes,
  notOnServer: notOnServer,
  decision: before == null ? null : _decided(before),
);

SavePlan _planned(SyncStatus? status) => SavePlan(
  identity: _identity,
  kind: SyncFileKind.save,
  decision: status == null ? null : _decided(status),
);

class _Sync implements ISyncProvider {
  _Sync(
    this.gameStatus, {
    this.fromEngine = false,
    this.awaitingConnection = false,
    this.status = SyncProviderStatus.connected,
    this.lastError,
  });

  final GameSyncStatus? gameStatus;
  final bool fromEngine;

  @override
  final bool awaitingConnection;

  @override
  final SyncProviderStatus status;

  @override
  final String? lastError;

  @override
  bool get isAuthenticated => true;

  @override
  GameSyncState? getGameSyncState(String gameId) {
    final status = gameStatus;
    return gameId != _game.romname || status == null
        ? null
        : GameSyncState(
            gameId: gameId,
            gameName: gameId,
            status: status,
            cloudEnabled: true,
            fromEngine: fromEngine,
          );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _game = GameModel(
  romname: 'Alpha.sfc',
  realname: 'Alpha',
  name: 'Alpha',
  year: '',
  developer: '',
  publisher: '',
  genre: '',
  players: '',
  rating: 0,
);

const _system = SystemModel(
  id: 'snes',
  folderName: 'snes',
  realName: 'Super Nintendo',
  iconImage: '',
  color: '#ff006a',
  screenscraperId: 4,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('a save after a run', () {
    test('goes by the outcome, not by how it stood before', () {
      final after = {
        for (final outcome in SaveRunOutcome.values)
          outcome: statusAfterRun(_ran(outcome)),
      };
      expect(after, {
        SaveRunOutcome.downloaded: SyncStatus.inSync,
        SaveRunOutcome.uploaded: SyncStatus.inSync,
        SaveRunOutcome.uploadedAsNew: SyncStatus.inSync,
        SaveRunOutcome.adopted: SyncStatus.inSync,
        SaveRunOutcome.reset: SyncStatus.downloadAgain,
        SaveRunOutcome.waiting: SyncStatus.conflict,
        SaveRunOutcome.dropped: SyncStatus.noSave,
        // Nothing moved: as decided.
        SaveRunOutcome.nothing: SyncStatus.newerOnServer,
        SaveRunOutcome.recorded: SyncStatus.newerOnServer,
        SaveRunOutcome.left: SyncStatus.newerOnServer,
        SaveRunOutcome.didNotSync: SyncStatus.newerOnServer,
      });
    });

    test('that waits only to be uploaded isn\'t in conflict', () {
      for (final note in [SaveRunNote.uploadFailed, SaveRunNote.stillWriting]) {
        expect(
          statusAfterRun(_ran(SaveRunOutcome.waiting, notes: [note])),
          SyncStatus.uploadDue,
          reason: note.name,
        );
      }
    });

    test('reset with no copy on the server has nothing to download', () {
      expect(
        statusAfterRun(_ran(SaveRunOutcome.reset, notOnServer: true)),
        SyncStatus.deletedOnServer,
      );
    });

    test('left as another core\'s says so', () {
      expect(
        statusAfterRun(
          _ran(SaveRunOutcome.left, notes: [SaveRunNote.otherCore]),
        ),
        SyncStatus.otherCore,
      );
    });

    test('with no decision can\'t be told', () {
      expect(
        statusAfterRun(_ran(SaveRunOutcome.didNotSync, before: null)),
        SyncStatus.unknown,
      );
    });
  });

  group('a game', () {
    test('shows each status alone', () {
      expect(
        {
          for (final status in SyncStatus.values)
            status: gameStatusOf([status]),
        },
        {
          SyncStatus.inSync: GameSyncStatus.upToDate,
          SyncStatus.uploadDue: GameSyncStatus.localOnly,
          SyncStatus.newerOnServer: GameSyncStatus.newerOnServer,
          SyncStatus.conflict: GameSyncStatus.waitingForLaunch,
          SyncStatus.deletedOnServer: GameSyncStatus.deletedOnServer,
          SyncStatus.downloadAgain: GameSyncStatus.downloadAgain,
          SyncStatus.otherCore: GameSyncStatus.upToDate,
          SyncStatus.unknown: GameSyncStatus.unknown,
          SyncStatus.noSave: GameSyncStatus.noSaveFound,
        },
      );
    });

    test('shows the first that holds among its saves, in any order', () {
      const order = [
        SyncStatus.conflict,
        SyncStatus.downloadAgain,
        SyncStatus.newerOnServer,
        SyncStatus.uploadDue,
        SyncStatus.unknown,
        SyncStatus.inSync,
        SyncStatus.deletedOnServer,
        SyncStatus.noSave,
      ];
      expect({...order, SyncStatus.otherCore}, SyncStatus.values.toSet());
      for (var i = 0; i < order.length; i++) {
        final rest = order.sublist(i);
        final expected = gameStatusOf([order[i]]);
        expect(gameStatusOf(rest), expected, reason: '$rest');
        expect(gameStatusOf(rest.reversed), expected, reason: '$rest');
      }
    });

    test('isn\'t marked by one save gone from the server', () {
      for (final other in [SyncStatus.inSync, SyncStatus.otherCore]) {
        expect(
          gameStatusOf([SyncStatus.deletedOnServer, other]),
          GameSyncStatus.upToDate,
        );
      }
    });

    test('with no save has none', () {
      expect(gameStatusOf(const []), GameSyncStatus.noSaveFound);
      expect(
        gameStatusOfPlan(const GamePassPlan(moment: SyncMoment.statusOnly)),
        GameSyncStatus.noSaveFound,
      );
      expect(
        gameStatusOfRun(const GamePassResult(moment: SyncMoment.launch)),
        GameSyncStatus.noSaveFound,
      );
    });

    test('planned stands as its saves were decided', () {
      GameSyncStatus of(List<SyncStatus?> saves) => gameStatusOfPlan(
        GamePassPlan(
          moment: SyncMoment.statusOnly,
          saves: [for (final save in saves) _planned(save)],
        ),
      );
      expect(
        of([SyncStatus.inSync, SyncStatus.conflict]),
        GameSyncStatus.waitingForLaunch,
      );
      expect(of([SyncStatus.inSync, null]), GameSyncStatus.unknown);
    });

    test(
      'that couldn\'t be planned or run can\'t be told, never "no save"',
      () {
        for (final failure in GamePassFailure.values) {
          expect(
            gameStatusOfPlan(
              GamePassPlan(moment: SyncMoment.statusOnly, failure: failure),
            ),
            GameSyncStatus.unknown,
            reason: failure.name,
          );
        }
        for (final refusal in GamePassRefusal.values) {
          expect(
            gameStatusOfRun(
              GamePassResult(moment: SyncMoment.launch, refusal: refusal),
            ),
            GameSyncStatus.unknown,
            reason: refusal.name,
          );
        }
      },
    );
  });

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

  Widget app(Widget child) => MediaQuery(
    data: const MediaQueryData(size: Size(1280, 720)),
    child: ScreenUtilInit(
      designSize: const Size(640, 480),
      builder: (_, _) => MaterialApp(
        localizationsDelegates:
            FlutterLocalization.instance.localizationsDelegates,
        supportedLocales: FlutterLocalization.instance.supportedLocales,
        home: Scaffold(body: child),
      ),
    ),
  );

  group('the icon', () {
    Future<(IconData, Color)> iconOf(
      WidgetTester tester,
      _Sync provider, {
      Color? muted,
    }) async {
      await tester.pumpWidget(
        app(
          NeoSyncStatusIcon(
            key: UniqueKey(),
            system: _system,
            game: _game,
            syncProvider: provider,
            mutedColor: muted,
            showBackground: false,
          ),
        ),
      );
      final icon = tester.widget<Icon>(find.byType(Icon));
      return (icon.icon!, icon.color!);
    }

    testWidgets('of every status, today\'s as they were', (tester) async {
      const muted = Color(0xFF123456);
      const expected = <GameSyncStatus, (IconData, Color)>{
        GameSyncStatus.upToDate: (
          Symbols.check_circle_outline_rounded,
          Color(0xFF79AA41),
        ),
        GameSyncStatus.localOnly: (Symbols.cloud_upload_rounded, Colors.orange),
        GameSyncStatus.cloudOnly: (
          Symbols.cloud_download_rounded,
          Colors.lightBlue,
        ),
        GameSyncStatus.syncing: (Symbols.sync_rounded, Colors.lightBlue),
        GameSyncStatus.disabled: (Symbols.cloud_off_rounded, muted),
        GameSyncStatus.quotaExceeded: (
          Symbols.storage_rounded,
          Colors.redAccent,
        ),
        GameSyncStatus.noSaveFound: (Symbols.save_alt_rounded, muted),
        GameSyncStatus.missingEmulator: (
          Symbols.videogame_asset_off_rounded,
          Colors.orange,
        ),
        GameSyncStatus.error: (Symbols.error_outline_rounded, Colors.red),
        // The engine's own.
        GameSyncStatus.waitingForLaunch: (
          Symbols.sync_problem_rounded,
          Colors.orange,
        ),
        GameSyncStatus.newerOnServer: (
          Symbols.cloud_download_rounded,
          Colors.lightBlue,
        ),
        GameSyncStatus.downloadAgain: (
          Symbols.cloud_download_rounded,
          Colors.lightBlue,
        ),
        GameSyncStatus.deletedOnServer: (Symbols.unpublished_rounded, muted),
        GameSyncStatus.unknown: (Symbols.help_rounded, muted),
      };
      expect(expected.keys.toSet(), GameSyncStatus.values.toSet());
      for (final MapEntry(key: status, value: icon) in expected.entries) {
        expect(
          await iconOf(tester, _Sync(status), muted: muted),
          icon,
          reason: status.name,
        );
      }
    });

    testWidgets('of the provider comes before a game\'s own', (tester) async {
      const status = GameSyncStatus.waitingForLaunch;
      expect(
        (await iconOf(tester, _Sync(status, awaitingConnection: true))).$1,
        Symbols.cloud_alert_rounded,
      );
      expect(
        (await iconOf(
          tester,
          _Sync(status, status: SyncProviderStatus.syncing),
        )).$1,
        Symbols.sync_rounded,
      );
      expect(
        (await iconOf(tester, _Sync(status, lastError: 'no'))).$1,
        Symbols.error_outline_rounded,
      );
    });
  });

  group('the text under Cloud Sync', () {
    String textOf(_Sync? provider, {bool enabled = true}) => cloudSyncText(
      enabled: enabled,
      provider: provider,
      romname: _game.romname,
    );

    test('says every status of the engine', () {
      expect(
        {
          for (final status in GameSyncStatus.values)
            status: textOf(_Sync(status, fromEngine: true)),
        },
        {
          GameSyncStatus.upToDate: AppLocale.synced,
          GameSyncStatus.localOnly: AppLocale.saveStatusUploadDue,
          GameSyncStatus.waitingForLaunch: AppLocale.saveStatusWaiting,
          GameSyncStatus.newerOnServer: AppLocale.saveStatusOnServer,
          GameSyncStatus.cloudOnly: AppLocale.saveStatusOnServer,
          GameSyncStatus.downloadAgain: AppLocale.saveStatusDownloadAgain,
          GameSyncStatus.deletedOnServer: AppLocale.saveStatusDeletedOnServer,
          GameSyncStatus.unknown: AppLocale.saveStatusUnknown,
          GameSyncStatus.noSaveFound: AppLocale.noSave,
          GameSyncStatus.syncing: AppLocale.syncing,
          GameSyncStatus.disabled: AppLocale.cloudSyncOff,
          GameSyncStatus.quotaExceeded: AppLocale.storageQuotaExceeded,
          GameSyncStatus.missingEmulator: AppLocale.noEmulator,
          GameSyncStatus.error: AppLocale.saveStatusError,
        },
      );
    });

    test('says only on or off for today\'s sync, whatever the status', () {
      for (final status in [...GameSyncStatus.values, null]) {
        expect(textOf(_Sync(status)), AppLocale.cloudSyncOn);
        expect(textOf(_Sync(status), enabled: false), AppLocale.cloudSyncOff);
      }
      expect(textOf(null), AppLocale.cloudSyncOn);
    });

    test('says what the icon shows first ahead of the engine\'s', () {
      const status = GameSyncStatus.waitingForLaunch;
      expect(
        textOf(_Sync(status, fromEngine: true), enabled: false),
        AppLocale.cloudSyncOff,
      );
      for (final provider in [
        _Sync(status, fromEngine: true, awaitingConnection: true),
        _Sync(status, fromEngine: true, status: SyncProviderStatus.syncing),
        _Sync(status, fromEngine: true, lastError: 'no'),
      ]) {
        expect(textOf(provider), AppLocale.cloudSyncOn);
      }
    });

    testWidgets('is the row\'s in the game\'s settings', (tester) async {
      Future<String> subtitle(_Sync provider) async {
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              ChangeNotifierProvider(create: (_) => RommProvider()),
              ChangeNotifierProvider(
                create: (_) => NeoSyncProvider(NeoSyncService()),
              ),
            ],
            child: app(
              GameSettingsManageTab(
                key: UniqueKey(),
                game: _game,
                system: _system,
                fileProvider: FileProvider(),
                syncProvider: provider,
                isAllMode: false,
              ),
            ),
          ),
        );
        await tester.pump();
        return tester
            .widget<SettingRow>(find.byType(SettingRow).first)
            .subtitle;
      }

      const status = GameSyncStatus.waitingForLaunch;
      expect(
        await subtitle(_Sync(status, fromEngine: true)),
        AppLocale.en[AppLocale.saveStatusWaiting],
      );
      expect(
        await subtitle(_Sync(GameSyncStatus.error)),
        AppLocale.en[AppLocale.cloudSyncOn],
      );
    });
  });

  test('a state is today\'s unless it says otherwise, and stays so', () {
    final today = GameSyncState(
      gameId: 'a',
      gameName: 'a',
      status: GameSyncStatus.error,
      cloudEnabled: true,
    );
    expect(today.fromEngine, isFalse);
    expect(today.copyWith(status: GameSyncStatus.upToDate).fromEngine, isFalse);
    final engine = today.copyWith(fromEngine: true);
    expect(engine.copyWith(gameName: 'b').fromEngine, isTrue);
  });
}
