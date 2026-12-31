import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/romm_rom_page.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/widgets/romm_download_notification_listener.dart';

class _TestRommProvider extends RommProvider {
  final Map<int, RommDownload> transfers = {};
  final Set<int> _activeIds = {};

  @override
  Set<int> get activeDownloadIds => Set.unmodifiable(_activeIds);

  @override
  RommDownload? downloadFor(int romId) => transfers[romId];

  void start(int id, {String? displayName, int received = 0, int? total}) {
    transfers[id] = RommDownload(
      romId: id,
      displayName: displayName ?? 'Game $id',
      received: received,
      total: total,
    );
    _activeIds.add(id);
    notifyListeners();
  }

  void progress(int id, int received, {int? total}) {
    final transfer = transfers[id]!;
    transfer.received = received;
    transfer.total = total;
    notifyListeners();
  }

  void finish(int id, RommDownloadStatus status) {
    transfers[id]!.status = status;
    _activeIds.remove(id);
    notifyListeners();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final notifications = GlobalNotificationService();
  late _TestRommProvider provider;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() {
    provider = _TestRommProvider();
    notifications.notifier.value = [];
  });

  tearDown(() {
    provider.dispose();
    notifications.notifier.value = [];
  });

  Future<void> pumpListener(
    WidgetTester tester, {
    Widget child = const SizedBox.shrink(),
  }) async {
    await tester.pumpWidget(
      ChangeNotifierProvider<RommProvider>.value(
        value: provider,
        child: MaterialApp(
          localizationsDelegates:
              FlutterLocalization.instance.localizationsDelegates,
          supportedLocales: FlutterLocalization.instance.supportedLocales,
          home: RommDownloadNotificationListener(child: child),
        ),
      ),
    );
    await tester.pump();
  }

  GlobalNotificationData downloadNotification() {
    return notifications.notifier.value.singleWhere(
      (notification) =>
          notification.id == RommDownloadNotificationListener.notificationId,
    );
  }

  testWidgets('publishes active and whole-percent progress updates', (
    tester,
  ) async {
    await pumpListener(tester);

    provider.start(1, received: 25, total: 100);
    await tester.pump();

    expect(downloadNotification().ongoing, isTrue);
    expect(downloadNotification().progress, 0.25);
    expect(downloadNotification().title, 'Game 1');
    expect(downloadNotification().message, contains('25%'));

    var samePercentUpdates = 0;
    void countUpdate() => samePercentUpdates++;
    notifications.notifier.addListener(countUpdate);
    provider.progress(1, 2501, total: 10000);
    await tester.pump();
    notifications.notifier.removeListener(countUpdate);
    expect(samePercentUpdates, 0);

    provider.progress(1, 67, total: 100);
    await tester.pump();

    expect(downloadNotification().progress, 0.67);
    expect(downloadNotification().message, contains('67%'));
  });

  testWidgets('keeps reporting after leaving the RomM tab', (tester) async {
    final showRommTab = ValueNotifier(true);
    addTearDown(showRommTab.dispose);
    await pumpListener(
      tester,
      child: ValueListenableBuilder<bool>(
        valueListenable: showRommTab,
        builder: (_, show, _) => Text(show ? 'RomM' : 'Games'),
      ),
    );
    provider.start(1, total: 100);
    await tester.pump();

    showRommTab.value = false;
    await tester.pump();
    provider.progress(1, 42, total: 100);
    await tester.pump();

    expect(find.text('Games'), findsOneWidget);
    expect(downloadNotification().progress, 0.42);
    expect(downloadNotification().title, 'Game 1');
    expect(downloadNotification().ongoing, isTrue);
  });

  testWidgets('aggregates concurrent transfers and supports unknown totals', (
    tester,
  ) async {
    await pumpListener(tester);

    provider.start(1, received: 50, total: 100);
    provider.start(2, received: 30);
    await tester.pump();

    expect(downloadNotification().ongoing, isTrue);
    expect(downloadNotification().progress, isNull);
    expect(downloadNotification().title, 'Game 1, Game 2');
    expect(downloadNotification().message, contains('Downloading'));

    provider.progress(2, 50, total: 100);
    await tester.pump();

    expect(downloadNotification().progress, 0.5);
  });

  testWidgets('bounds the active game-name summary', (tester) async {
    await pumpListener(tester);
    for (var id = 1; id <= 5; id++) {
      provider.start(id, total: 100);
    }
    await tester.pump();

    expect(downloadNotification().title, 'Game 1, Game 2, Game 3 and 2 more');
  });

  testWidgets('tracks bulk progress and its terminal summary', (tester) async {
    await pumpListener(tester);
    final roms = [
      for (var id = 1; id <= 2; id++)
        RommRom(
          id: id,
          name: 'Game $id',
          platformId: 1,
          platformSlug: 'nes',
          fsName: 'game$id.nes',
          fsNameNoExt: 'game$id',
          fsExtension: 'nes',
          fsSizeBytes: 100,
        ),
    ];
    final gates = {for (final rom in roms) rom.id: Completer<void>()};

    final run = provider.bulkSync.run(
      sourceLabel: 'NES',
      fetchPage: ({required limit, required offset}) async =>
          RommRomPage(items: roms, total: roms.length),
      isDownloaded: (_) async => false,
      download: (rom) async {
        provider.start(rom.id, displayName: rom.name, total: 100);
        await gates[rom.id]!.future;
        provider.finish(rom.id, RommDownloadStatus.completed);
        return provider.downloadFor(rom.id)!;
      },
      concurrency: 2,
    );
    await tester.pump();

    provider.progress(1, 25, total: 100);
    provider.progress(2, 50, total: 100);
    await tester.pump();
    expect(downloadNotification().progress, 0.375);
    expect(downloadNotification().title, 'Game 1, Game 2');

    gates[1]!.complete();
    await tester.pump();
    expect(downloadNotification().progress, 0.75);
    expect(downloadNotification().title, 'Game 2');

    gates[2]!.complete();
    await run;
    await tester.pump();

    final notification = downloadNotification();
    expect(notification.ongoing, isFalse);
    expect(notification.progress, isNull);
    expect(notification.type, GlobalNotificationType.success);
    expect(
      notification.message,
      AppLocale.en[AppLocale.rommSyncComplete]!.replaceFirst('{count}', '2'),
    );
  });

  testWidgets('cleans up progress on every terminal state', (tester) async {
    await pumpListener(tester);

    final cases = <(RommDownloadStatus, GlobalNotificationType, String)>[
      (
        RommDownloadStatus.completed,
        GlobalNotificationType.success,
        AppLocale.en[AppLocale.rommDownloadComplete]!,
      ),
      (
        RommDownloadStatus.failed,
        GlobalNotificationType.error,
        AppLocale.en[AppLocale.rommDownloadFailed]!,
      ),
      (
        RommDownloadStatus.cancelled,
        GlobalNotificationType.info,
        AppLocale.en[AppLocale.rommDownloadCancelled]!,
      ),
    ];

    for (final (index, state) in cases.indexed) {
      provider.start(index, received: 50, total: 100);
      await tester.pump();
      provider.finish(index, state.$1);
      await tester.pump();

      final notification = downloadNotification();
      expect(notification.ongoing, isFalse);
      expect(notification.progress, isNull);
      expect(notification.title, isNull);
      expect(notification.type, state.$2);
      expect(notification.message, state.$3);
    }
  });
}
