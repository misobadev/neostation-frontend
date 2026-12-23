import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_screenutil/flutter_screenutil.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/neo_sync_models.dart';
import 'package:neostation/providers/neo_sync_provider.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/neo_sync_dialogs.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/save_list_view.dart';
import 'package:neostation/screens/neo_sync_screen/login_screen/save_versions_dialog.dart';
import 'package:neostation/services/gamepad/gamepad_navigation_manager.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/sfx_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'gamepad_test_clock.dart';

/// A cloud save's versions: listing them, restoring one, and servers that
/// don't keep any.
NeoSyncFile _save(int n, {String type = 'save', String? device}) => NeoSyncFile(
  id: 'save-$n',
  fileName: 'game$n.srm',
  filePath: 'snes/game$n.srm',
  fileSize: 8192,
  gameName: 'Game $n',
  uploadedAt: DateTime(2026, 1, n),
  userId: 'user',
  type: type,
  systemName: 'snes',
  updatedByDeviceName: device,
);

NeoSyncSaveVersion _version(int revision, {bool current = false}) =>
    NeoSyncSaveVersion(
      revision: revision,
      current: current,
      fileSize: 100 * revision,
      createdAt: DateTime(2026, 2, revision, 10),
      deviceName: 'Deck $revision',
    );

class _FakeService extends NeoSyncService {
  List<NeoSyncFile> files = [_save(1), _save(2)];
  ({List<NeoSyncSaveVersion>? versions, bool unsupported}) answer = (
    versions: [_version(3, current: true), _version(2), _version(1)],
    unsupported: false,
  );
  NeoSyncRestoreResult result = NeoSyncRestoreResult.restored;
  final restores = <(String, int, int)>[];
  Completer<void>? gate;
  int listings = 0;

  @override
  Future<Map<String, dynamic>> getFiles({NeoSyncFileFilter? filter}) async {
    listings++;
    return {'success': true, 'files': files, 'total': files.length};
  }

  @override
  Future<Map<String, dynamic>> getQuota() async => {'success': false};

  @override
  Future<({List<NeoSyncSaveVersion>? versions, bool unsupported})>
  getSaveVersions(String fileId) async => answer;

  @override
  Future<NeoSyncRestoreResult> restoreSaveVersion(
    String fileId, {
    required int revision,
    required int baseRevision,
  }) async {
    restores.add((fileId, revision, baseRevision));
    await gate?.future;
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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
  setUp(resetGamepadClock);
  tearDown(restoreGamepadClock);

  group('the service', () {
    NeoSyncService serviceWith(MockClientHandler handler) =>
        NeoSyncService(client: MockClient(handler));

    test('reads the versions, skipping what it can\'t', () async {
      late Uri asked;
      final result = await serviceWith((request) async {
        asked = request.url;
        return http.Response(
          jsonEncode({
            'file_id': 'x',
            'versions': [
              {
                'revision': 4,
                'current': true,
                'file_size': 12,
                'created_at': '2026-12-22T10:00:00Z',
                'device': {'id': 'd', 'name': 'Deck'},
              },
              {
                'revision': 3,
                'current': false,
                'file_size': 9,
                'created_at': '2026-12-21T10:00:00Z',
                'device': null,
              },
              {'revision': 'no'},
            ],
          }),
          200,
        );
      }).getSaveVersions('x');
      expect(asked.path, '/api/v2/files/x/versions');
      expect(result.unsupported, isFalse);
      expect(
        [
          for (final v in result.versions!)
            (v.revision, v.current, v.fileSize, v.deviceName),
        ],
        [(4, true, 12, 'Deck'), (3, false, 9, null)],
      );
    });

    test('tells a server without history from a save that is gone', () async {
      final old = await serviceWith(
        (_) async => http.Response('404 page not found\n', 404),
      ).getSaveVersions('x');
      expect(old, (versions: null, unsupported: true));
      final gone = await serviceWith(
        (_) async => http.Response('{"error":"file not found"}', 404),
      ).getSaveVersions('x');
      expect(gone, (versions: null, unsupported: false));
      final offline = await serviceWith(
        (_) async => throw http.ClientException('offline'),
      ).getSaveVersions('x');
      expect(offline, (versions: null, unsupported: false));
    });

    for (final (status, expected) in [
      (200, NeoSyncRestoreResult.restored),
      (409, NeoSyncRestoreResult.changedElsewhere),
      (404, NeoSyncRestoreResult.changedElsewhere),
      (400, NeoSyncRestoreResult.failed),
      (500, NeoSyncRestoreResult.failed),
    ]) {
      test('a restore answered with $status is $expected', () async {
        late http.Request sent;
        final result = await serviceWith((request) async {
          sent = request;
          return http.Response('{}', status);
        }).restoreSaveVersion('x', revision: 2, baseRevision: 5);
        expect(result, expected);
        expect(sent.method, 'POST');
        expect(sent.url.path, '/api/v2/files/x/versions/2/restore');
        expect(jsonDecode(sent.body), {'base_revision': 5});
      });
    }
  });

  group('the dialogue', () {
    late _FakeService service;

    Future<void> press(WidgetTester tester, LogicalKeyboardKey key) async {
      advanceGamepadClock(const Duration(milliseconds: 600));
      await tester.pump();
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    Future<void> open(WidgetTester tester, [_FakeService? using]) async {
      service = using ?? _FakeService();
      final provider = NeoSyncProvider(service);
      await provider.loadOnlineFiles();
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
              home: ChangeNotifierProvider<NeoSyncProvider>.value(
                value: provider,
                child: Scaffold(body: SaveListView(onBack: () {})),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      expect(find.byType(SaveVersionsDialog), findsOneWidget);
    }

    Future<void> finish(WidgetTester tester) async {
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
    }

    testWidgets('lists the versions with their device, and restores one from '
        'the revision on screen', (tester) async {
      await open(tester);
      expect(find.text('Current'), findsOneWidget);
      expect(find.text('Deck 2  ·  200 B'), findsOneWidget);

      // A on the current version does nothing.
      await press(tester, LogicalKeyboardKey.enter);
      expect(find.text('Restore this version?'), findsNothing);

      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      expect(find.text('Restore this version?'), findsOneWidget);
      expect(service.restores, isEmpty);

      final before = service.listings;
      await press(tester, LogicalKeyboardKey.enter);
      expect(service.restores, [('save-1', 2, 3)]);
      expect(service.listings, before + 1);
      expect(find.byType(SaveVersionsDialog), findsNothing);
      await finish(tester);
    });

    for (final (name, key) in [
      ('B', LogicalKeyboardKey.backspace),
      ('Escape', LogicalKeyboardKey.escape),
    ]) {
      testWidgets('$name leaves the question, then the dialogue', (
        tester,
      ) async {
        final depth = GamepadNavigationManager.stackDepth;
        await open(tester);
        await press(tester, LogicalKeyboardKey.arrowDown);
        await press(tester, LogicalKeyboardKey.enter);
        await press(tester, key);
        expect(find.text('Restore this version?'), findsNothing);
        expect(find.byType(SaveVersionsDialog), findsOneWidget);
        await press(tester, key);
        expect(find.byType(SaveVersionsDialog), findsNothing);
        expect(service.restores, isEmpty);
        expect(GamepadNavigationManager.stackDepth, depth + 1);
        await finish(tester);
      });
    }

    testWidgets('a save another device changed is listed again', (
      tester,
    ) async {
      await open(
        tester,
        _FakeService()..result = NeoSyncRestoreResult.changedElsewhere,
      );
      service.answer = (
        versions: [_version(4, current: true), _version(3)],
        unsupported: false,
      );
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      await press(tester, LogicalKeyboardKey.enter);
      expect(
        find.text(AppLocale.en[AppLocale.saveVersionsChanged]!),
        findsOneWidget,
      );
      expect(find.text('Deck 4  ·  400 B'), findsOneWidget);
      await finish(tester);
    });

    testWidgets('nothing closes it, or restores twice, while it restores', (
      tester,
    ) async {
      final gate = Completer<void>();
      await open(tester, _FakeService()..gate = gate);
      await press(tester, LogicalKeyboardKey.arrowDown);
      await press(tester, LogicalKeyboardKey.enter);
      for (final key in [
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.enter,
        LogicalKeyboardKey.backspace,
        LogicalKeyboardKey.escape,
      ]) {
        advanceGamepadClock(const Duration(milliseconds: 600));
        await tester.sendKeyEvent(key);
        await tester.pump();
      }
      await tester.tapAt(const Offset(5, 5));
      await tester.pump(const Duration(milliseconds: 400));
      expect(service.restores, hasLength(1));
      expect(find.byType(SaveVersionsDialog), findsOneWidget);
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(SaveVersionsDialog), findsNothing);
      await finish(tester);
    });

    testWidgets('a server without history says so, and Delete still works', (
      tester,
    ) async {
      await open(
        tester,
        _FakeService()..answer = (versions: null, unsupported: true),
      );
      expect(
        find.text(AppLocale.en[AppLocale.saveVersionsUnsupported]!),
        findsOneWidget,
      );
      await press(tester, LogicalKeyboardKey.enter);
      expect(find.byType(DeleteCloudSaveDialog), findsOneWidget);
      await press(tester, LogicalKeyboardKey.backspace);
      await finish(tester);
    });

    testWidgets('the save under the grid names its device and kind', (
      tester,
    ) async {
      await open(
        tester,
        _FakeService()
          ..files = [_save(1, type: 'state', device: 'Steam Deck'), _save(2)],
      );
      await press(tester, LogicalKeyboardKey.backspace);
      expect(find.textContaining('Steam Deck'), findsOneWidget);
      expect(find.text('State  ·  8.0 KB'), findsOneWidget);
      await finish(tester);
    });
  });
}
