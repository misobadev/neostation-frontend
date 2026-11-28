import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/utils/app_config.dart';

void main() {
  const syncOverride = String.fromEnvironment('NEOSYNC_SYNC_URL');

  test('NeoSync sync URL is production unless overridden', () {
    expect(
      AppConfig.neoSyncBaseUrl,
      syncOverride.isEmpty ? 'https://sync.neosync.cloud' : syncOverride,
    );
  });

  test('auth and billing default to production', () {
    if (const String.fromEnvironment('NEOSYNC_AUTH_URL').isEmpty) {
      expect(AppConfig.authBaseUrl, 'https://auth.neosync.cloud');
    }
    if (const String.fromEnvironment('NEOSYNC_BILLING_URL').isEmpty) {
      expect(AppConfig.billingBaseUrl, 'https://billing.neosync.cloud');
    }
  });
}
