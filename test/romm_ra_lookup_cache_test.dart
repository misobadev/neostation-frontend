import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/services/romm_service.dart';

import 'database_test_helper.dart';

/// The Achievement of the Week card asks RomM for the week's game by its
/// RetroAchievements id. A miss used to be kept for the rest of the session,
/// so a lookup that answered before RomM had the game (or before it was
/// ready) hid the download until the app restarted. Only a match is kept now.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final helper = DatabaseTestHelper();

  setUp(helper.setUp);

  tearDown(() async {
    RommService.debugUseHttpClient(null);
    await helper.tearDown();
  });

  const title = 'Wario: Master of Disguise';
  final wario = {
    'id': 21018,
    'name': title,
    'platform_id': 4,
    'platform_slug': 'nds',
    'fs_name': 'Wario.nds',
    'ra_id': 1200,
  };

  _ConnectedProvider provider() {
    final provider = _ConnectedProvider();
    provider.service.configure(
      serverUrl: 'http://romm.test',
      apiKey: 'test-key',
    );
    addTearDown(provider.dispose);
    return provider;
  }

  /// Serves [pages] in turn, one per request, and counts the requests.
  List<Uri> serve(List<List<Map<String, Object>>> pages) {
    final requests = <Uri>[];
    RommService.debugUseHttpClient(
      MockClient((request) async {
        final items = pages[requests.length.clamp(0, pages.length - 1)];
        requests.add(request.url);
        return http.Response(
          jsonEncode({'items': items, 'total': items.length}),
          200,
        );
      }),
    );
    return requests;
  }

  test('a miss is asked again, and finds the game once RomM has it', () async {
    final requests = serve([
      const [],
      [wario],
    ]);
    final romm = provider();

    final first = await romm.findRomByRaGameIdResult(1200, title);
    expect(first.status, RommRaLookupStatus.missing);

    final second = await romm.findRomByRaGameIdResult(1200, title);
    expect(second.status, RommRaLookupStatus.found);
    expect(second.rom?.id, 21018);
    expect(requests, hasLength(2));
    expect(requests.first.queryParameters['search_term'], title);
  });

  test('a match is kept, so the card does not ask twice', () async {
    final requests = serve([
      [wario],
    ]);
    final romm = provider();

    await romm.findRomByRaGameIdResult(1200, title);
    final again = await romm.findRomByRaGameIdResult(1200, title);

    expect(again.status, RommRaLookupStatus.found);
    expect(again.rom?.id, 21018);
    expect(requests, hasLength(1));
  });

  test('a title match with another RetroAchievements id is a miss', () async {
    serve([
      [
        {...wario, 'ra_id': 999},
      ],
    ]);

    final result = await provider().findRomByRaGameIdResult(1200, title);

    expect(result.status, RommRaLookupStatus.missing);
    expect(result.rom, isNull);
  });
}

class _ConnectedProvider extends RommProvider {
  @override
  bool get isConnected => true;
}
