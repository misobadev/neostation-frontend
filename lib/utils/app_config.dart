class AppConfig {
  // NeoSync URLs can be overridden at build time to test against a local
  // NeoSync environment, for example with `./run-debug.sh -e .env.local`:
  //
  //   NEOSYNC_AUTH_URL=http://192.168.1.20:58080
  //   NEOSYNC_SYNC_URL=http://192.168.1.20:58082
  //
  // The override applies to debug and profile builds only: release builds
  // always use the production URLs, so a stray define can never send users'
  // tokens elsewhere. An empty value means no override.
  // Same value as Flutter's kReleaseMode, read directly so this file stays
  // plain Dart (test_pure loads it without Flutter).
  static const bool _isRelease = bool.fromEnvironment('dart.vm.product');
  static const String _authOverride = String.fromEnvironment(
    'NEOSYNC_AUTH_URL',
  );
  static const String _syncOverride = String.fromEnvironment(
    'NEOSYNC_SYNC_URL',
  );
  static const String _billingOverride = String.fromEnvironment(
    'NEOSYNC_BILLING_URL',
  );

  /// Base URL for the authentication service.
  static const String authBaseUrl = (_isRelease || _authOverride == '')
      ? 'https://auth.neosync.cloud'
      : _authOverride;

  /// Base URL for the NeoSync cloud synchronization service.
  static const String neoSyncBaseUrl = (_isRelease || _syncOverride == '')
      ? 'https://sync.neosync.cloud'
      : _syncOverride;

  /// Base URL for the billing and subscription management service.
  static const String billingBaseUrl = (_isRelease || _billingOverride == '')
      ? 'https://billing.neosync.cloud'
      : _billingOverride;

  /// WebSocket endpoint for the real-time notification service.
  ///
  /// Must stay `wss://`: the connection authenticates with the session token
  /// in its query string, and that token also authorises the sync and billing
  /// APIs.
  static const String notifyBaseUrl = 'wss://notify.neosync.cloud/ws';

  /// Base URL for the NeoAssets public catalog API (system art packs).
  ///
  /// The `/api/v1/packs` endpoints are public and need no token or account.
  /// The scraping endpoints use [neoAssetsScrapeBaseUrl].
  static const String neoAssetsApiBaseUrl = 'https://api.neoassets.dev';

  /// CDN that serves the NeoAssets pack images.
  static const String neoAssetsCdnBaseUrl = 'https://cdn.neoassets.dev';

  /// Base URL of the NeoAssets scraping API (`/api/v1/scrape/*`), the
  /// metadata provider that replaces ScreenScraper over time.
  ///
  /// Overridable at build time (`--dart-define=NEOASSETS_SCRAPE_URL=...`) so a
  /// local instance can be targeted; the Android emulator reaches the host's
  /// `localhost` as `10.0.2.2`.
  static const String neoAssetsScrapeBaseUrl = String.fromEnvironment(
    'NEOASSETS_SCRAPE_URL',
    defaultValue: neoAssetsApiBaseUrl,
  );

  /// NeoStation's NeoAssets developer application, provided at build time
  /// like the ScreenScraper developer credentials. Without them the
  /// NeoAssets metadata provider reports itself as unavailable.
  static const String neoAssetsClientId = String.fromEnvironment(
    'NEOASSETS_CLIENT_ID',
  );
  static const String neoAssetsClientSecret = String.fromEnvironment(
    'NEOASSETS_CLIENT_SECRET',
  );

  /// Where users create the personal API key NeoStation signs in with.
  static const String neoAssetsProfileUrl = 'https://neoassets.dev/app/profile';
}
