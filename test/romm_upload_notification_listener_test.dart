import 'package:flutter/material.dart';
import 'package:flutter_localization/flutter_localization.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/l10n/app_locale.dart';
import 'package:neostation/services/global_notification_service.dart';
import 'package:neostation/sync/providers/romm_provider.dart';
import 'package:neostation/sync/sync_manager.dart';
import 'package:neostation/widgets/romm_upload_notification_listener.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'romm_save_inventory_fakes.dart' show InventorySync;

class _Romm extends InventorySync
    with ChangeNotifier
    implements RomMSyncProvider {
  _Romm() : super(RomMSyncProvider.kProviderId);

  @override
  final ValueNotifier<RommUploadFailures> uploadFailures = ValueNotifier(
    RommUploadFailures.none,
  );

  @override
  final ValueNotifier<List<String>> gamesNotOnServer = ValueNotifier(const []);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final manager = SyncManager.instance;
  final notifications = GlobalNotificationService();
  late _Romm romm;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await FlutterLocalization.instance.ensureInitialized();
    FlutterLocalization.instance.init(
      mapLocales: [MapLocale('en', AppLocale.en)],
      initLanguageCode: 'en',
    );
  });

  setUp(() {
    notifications.notifier.value = [];
    romm = _Romm();
    manager.register(romm);
  });

  tearDown(() {
    manager.unregister(RomMSyncProvider.kProviderId);
    romm.uploadFailures.dispose();
    romm.gamesNotOnServer.dispose();
    romm.dispose();
    notifications.notifier.value = [];
  });

  /// Settled, as the app's localizations load before anything builds.
  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates:
            FlutterLocalization.instance.localizationsDelegates,
        supportedLocales: FlutterLocalization.instance.supportedLocales,
        home: ChangeNotifierProvider<SyncManager>.value(
          value: manager,
          child: const RommUploadNotificationListener(child: SizedBox()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  String failedFor(String games) => AppLocale
      .en[AppLocale.rommUploadsFailedFor]!
      .replaceFirst('{games}', games);

  String notOnServer(String games) => AppLocale
      .en[AppLocale.rommGamesNotOnServer]!
      .replaceFirst('{games}', games);

  List<String> shown() => [for (final n in notifications.notifier.value) n.id];

  testWidgets('names up to four games, else three and the rest', (
    tester,
  ) async {
    await pump(tester);

    romm.uploadFailures.value = const RommUploadFailures(['Alpha', 'Beta']);
    expect(
      notifications.notifier.value.single.message,
      failedFor('Alpha, Beta'),
    );

    // Never "and 1 more" for a name that fits in its place.
    romm.uploadFailures.value = const RommUploadFailures([
      'Alpha',
      'Beta',
      'Gamma',
      'Delta',
    ]);
    expect(
      notifications.notifier.value.single.message,
      failedFor('Alpha, Beta, Gamma, Delta'),
    );

    romm.uploadFailures.value = const RommUploadFailures([
      'Alpha',
      'Beta',
      'Gamma',
      'Delta',
      'Epsilon',
    ]);
    final notification = notifications.notifier.value.single;
    expect(notification.message, failedFor('Alpha, Beta, Gamma and 2 more'));
    expect(notification.type, GlobalNotificationType.error);
  });

  testWidgets('a failure that names no game says so', (tester) async {
    await pump(tester);

    romm.uploadFailures.value = const RommUploadFailures(
      [],
      unidentified: true,
    );

    expect(
      notifications.notifier.value.single.message,
      AppLocale.en[AppLocale.rommUploadsFailed],
    );
  });

  testWidgets('one notification is replaced, then dismissed, alone', (
    tester,
  ) async {
    await pump(tester);
    romm.uploadFailures.value = const RommUploadFailures(['Alpha']);
    notifications.show(id: 'unrelated', message: 'Another notification');

    romm.uploadFailures.value = const RommUploadFailures(['Beta']);
    expect(shown(), [
      'unrelated',
      RommUploadNotificationListener.notificationId,
    ]);

    romm.uploadFailures.value = RommUploadFailures.none;
    expect(shown(), ['unrelated']);
  });

  testWidgets('stops listening once it is gone', (tester) async {
    await pump(tester);
    await tester.pumpWidget(const SizedBox());

    romm.uploadFailures.value = const RommUploadFailures(['Alpha']);

    expect(shown(), isEmpty);
  });

  // NEO-315: a game whose link names a game the server no longer has is not
  // a failed upload, so it is not told to check the connection.
  group('games no longer on the server', () {
    testWidgets('are named in a notice of their own', (tester) async {
      await pump(tester);

      romm.gamesNotOnServer.value = const ['Alpha', 'Beta'];

      final notification = notifications.notifier.value.single;
      expect(notification.id, RommUploadNotificationListener.notOnServerId);
      expect(notification.message, notOnServer('Alpha, Beta'));

      romm.gamesNotOnServer.value = const [
        'Alpha',
        'Beta',
        'Gamma',
        'Delta',
        'Epsilon',
      ];
      expect(
        notifications.notifier.value.single.message,
        notOnServer('Alpha, Beta, Gamma and 2 more'),
      );
    });

    testWidgets('show beside failed uploads, and go on their own', (
      tester,
    ) async {
      await pump(tester);

      romm.uploadFailures.value = const RommUploadFailures(['Alpha']);
      romm.gamesNotOnServer.value = const ['Beta'];

      expect(shown(), [
        RommUploadNotificationListener.notificationId,
        RommUploadNotificationListener.notOnServerId,
      ]);
      expect(notifications.notifier.value.first.message, failedFor('Alpha'));
      expect(notifications.notifier.value.last.message, notOnServer('Beta'));

      romm.gamesNotOnServer.value = const [];
      expect(shown(), [RommUploadNotificationListener.notificationId]);
    });

    testWidgets('stop showing once the listener is gone', (tester) async {
      await pump(tester);
      await tester.pumpWidget(const SizedBox());

      romm.gamesNotOnServer.value = const ['Alpha'];

      expect(shown(), isEmpty);
    });
  });
}
