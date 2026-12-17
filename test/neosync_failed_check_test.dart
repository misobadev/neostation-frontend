import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';

// NEO-337. Before an upload, NeoSync asks the server about the save
// (`/api/v2/files/check`); its verdict is what gives the upload a base, and
// the base is what lets the server refuse it over a newer copy from another
// device. A check that timed out already stopped the sync, but one the server
// answered with an error, or with something that couldn't be read, reported
// "needs sync" and the upload went ahead with no base: the server's file-time
// rule alone then decided whether this device's copy replaced the cloud's.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  final helper = DatabaseTestHelper();
  late Directory dir;
  late File file;

  setUp(() async {
    final db = await helper.setUp();
    await db.execute(SqliteMigrations.createAppNeoSyncStateTableSql);
    // In memory, so nothing reaches the keyring or the user-data folder; an
    // upload is only sent with a token.
    CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
    await CredentialStore.write('auth_token', 'stored-jwt');
    dir = await Directory.systemTemp.createTemp('neosync_failed_check_');
    file = File('${dir.path}/Game.srm')..writeAsBytesSync([1, 2, 3]);
  });

  tearDown(() async {
    CredentialStore.debugReset();
    await helper.tearDown();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  /// A NeoSync server that answers the file check with [status] and [body],
  /// registers the install, and accepts any upload; [paths] records every
  /// request it was sent.
  http.Client server(int status, String body, List<String> paths) =>
      MockClient.streaming((request, requestBody) async {
        paths.add(request.url.path);
        await requestBody.drain<void>();
        http.StreamedResponse answer(int code, Object json) =>
            http.StreamedResponse(
              Stream.value(utf8.encode(jsonEncode(json))),
              code,
            );
        switch (request.url.path) {
          case '/api/v2/files/check':
            return http.StreamedResponse(
              Stream.value(utf8.encode(body)),
              status,
            );
          case '/api/v2/devices':
            return answer(201, {'device_id': 'device-1'});
          case '/api/v2/upload':
            return answer(200, {
              'success': true,
              'file': {'id': 'save-1', 'revision': 1},
            });
        }
        return answer(404, {'error': 'not found'});
      });

  Future<Map<String, dynamic>> sync(http.Client client) {
    final service = NeoSyncService(client: client);
    addTearDown(service.dispose);
    return service.syncFile(file, 'Game').timeout(const Duration(seconds: 10));
  }

  for (final (what, status, body) in [
    ('a server error (500)', 500, '{"error": "internal"}'),
    ('an unavailable server (503)', 503, '<html>Service Unavailable</html>'),
    ('a refused request (401)', 401, '{"error": "unauthorized"}'),
    ('a missing route (404)', 404, '{"error": "not found"}'),
    ('a 200 that is not JSON', 200, '<html>proxy login</html>'),
    ('a 200 holding a list', 200, '[]'),
    ('a 200 holding null', 200, 'null'),
  ]) {
    test('a check answered with $what stops the sync and uploads '
        'nothing', () async {
      final paths = <String>[];

      final result = await sync(server(status, body, paths));

      expect(result['success'], isFalse);
      expect(result['message'], startsWith('Network error:'));
      expect(result['message'], contains('could not check the file'));
      expect(paths, contains('/api/v2/files/check'));
      expect(paths, isNot(contains('/api/v2/upload')));
    });
  }

  test('a check that fails to reach the server stops the sync and uploads '
      'nothing', () async {
    // No connection at all (refused, DNS, TLS): the usual offline case.
    final paths = <String>[];
    final client = MockClient.streaming((request, body) async {
      paths.add(request.url.path);
      await body.drain<void>();
      if (request.url.path == '/api/v2/files/check') {
        throw http.ClientException('Connection refused', request.url);
      }
      // The install registers; an upload, were one sent, would be accepted.
      final answer = request.url.path == '/api/v2/devices'
          ? {'device_id': 'device-1'}
          : {
              'success': true,
              'file': {'id': 'save-1', 'revision': 1},
            };
      return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(answer))),
        request.url.path == '/api/v2/devices' ? 201 : 200,
      );
    });

    final result = await sync(client);

    expect(result['success'], isFalse);
    expect(result['message'], contains('could not check the file'));
    expect(result['message'], isNot(contains('HTTP')));
    expect(paths, contains('/api/v2/files/check'));
    expect(paths, isNot(contains('/api/v2/upload')));
  });

  test('the status of a refused check is in the message', () async {
    final result = await sync(server(500, '{}', []));

    expect(result['message'], contains('HTTP 500'));
  });

  test('a check that answers says what the server knows, and an upload '
      'follows', () async {
    // The harness reaches the upload when the check is good: the tests above
    // stop because of the check, not because of the harness.
    final paths = <String>[];

    await sync(
      server(
        200,
        jsonEncode({
          'exists': false,
          'needs_sync': true,
          'remote_newer': false,
          'verdict': 'missing',
        }),
        paths,
      ),
    );

    expect(paths, contains('/api/v2/upload'));
  });

  test('checkFileExists marks a failed check, and a good one is not '
      'marked', () async {
    final failedService = NeoSyncService(
      client: server(502, 'bad gateway', []),
    );
    addTearDown(failedService.dispose);
    final failed = await failedService.checkFileExists('Game.srm', 'hash', 3);
    expect(failed['check_failed'], isTrue);
    expect(failed['status'], 502);
    expect(failed.containsKey('timed_out'), isFalse);

    final goodService = NeoSyncService(
      client: server(
        200,
        jsonEncode({'exists': true, 'needs_sync': false}),
        [],
      ),
    );
    addTearDown(goodService.dispose);
    final good = await goodService.checkFileExists('Game.srm', 'hash', 3);
    expect(good.containsKey('check_failed'), isFalse);
    expect(good['needs_sync'], isFalse);
  });
}
