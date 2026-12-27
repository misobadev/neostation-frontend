import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/neo_sync_service.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_credential_backends.dart';
import 'support/runaway_body.dart';

/// A NeoSync download read the whole file into memory before anything
/// compared its size with the size the server named, so a server (or
/// whatever answers at the signed address) that sent far more made the app
/// hold all of it. A download given a limit stops reading once the file
/// passes the smaller of that limit and the size named for it. One given
/// none reads everything, as it always did.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const signedUrl = 'https://r2.test/blob/save-1?X-Amz-Signature=s3cr3t';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    CredentialStore.debugUseBackends(
      secure: MemoryBackend()..values['auth_token'] = 'stored-jwt',
      file: null,
    );
  });

  tearDown(CredentialStore.debugReset);

  http.StreamedResponse json(Object body, [int status = 200]) =>
      http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(body))),
        status,
      );

  /// The request for the signed address, once one was sent.
  http.BaseRequest? blobRequest;

  setUp(() => blobRequest = null);

  /// A NeoSync service whose server names the download as [named] says and
  /// answers the signed address with [blob].
  NeoSyncService service({
    required Map<String, Object?> named,
    required http.StreamedResponse Function() blob,
  }) => NeoSyncService(
    client: MockClient.streaming((request, body) async {
      await body.drain<void>();
      switch (request.url.path) {
        case '/api/v2/devices':
          return json({'device_id': 'device-1'}, 201);
        case '/api/v2/download':
          return json({'download_url': signedUrl, ...named});
      }
      blobRequest = request;
      return blob();
    }),
    describeDevice: () async => NeoSyncDeviceDescription(
      name: 'Device',
      platform: 'linux',
      appVersion: '1.0.0',
    ),
  );

  /// Whether the request for the signed address was sent abortable and its
  /// abort has fired. That a real client then closes the connection is
  /// `download_connection_closed_test.dart`'s.
  Future<bool> blobAborted() async {
    final request = blobRequest;
    if (request is! http.Abortable) return false;
    final trigger = request.abortTrigger;
    if (trigger == null) return false;
    return trigger
        .then((_) => true)
        .timeout(const Duration(seconds: 1), onTimeout: () => false);
  }

  Map<String, Object?> row(Object? size) => {
    'id': 'save-1',
    'file_path': 'Game.srm',
    'file_size': size,
  };

  group('a download with a limit', () {
    test('reads a file within it, with what the server said of it', () async {
      final result = await service(
        named: {'metadata': row(3), 'revision': 2},
        blob: () => http.StreamedResponse(Stream.value(const [1, 2, 3]), 200),
      ).downloadFileWithin('save-1', maxBytes: 100);

      expect(result['success'], isTrue);
      expect(result['data'], [1, 2, 3]);
      expect(result['raw_revision'], 2);
      expect(result['metadata'], row(3));
      expect(result.containsKey('too_large'), isFalse);
    });

    test('reads a file of exactly the size named for it', () async {
      final result = await service(
        named: {'metadata': row(4)},
        blob: () => http.StreamedResponse(
          Stream.fromIterable([
            [1, 2],
            [3, 4],
          ]),
          200,
        ),
      ).downloadFileWithin('save-1', maxBytes: 100);

      expect(result['success'], isTrue);
      expect(result['data'], [1, 2, 3, 4]);
    });

    test('stops at the size named for the file when that is the '
        'smaller', () async {
      final body = RunawayBody(2);

      final result = await service(
        named: {'metadata': row(4)},
        blob: () => http.StreamedResponse(body.stream, 200),
      ).downloadFileWithin('save-1', maxBytes: 100);

      expect(result['too_large'], isTrue);
      // 2, 4, then 6 bytes: the third chunk passes the 4 named.
      expect(body.chunksSent, 3);
      expect(body.cancelled, isTrue);
      expect(await blobAborted(), isTrue);
    });

    test('stops at the limit when that is the smaller', () async {
      final body = RunawayBody(2);

      final result = await service(
        named: {'metadata': row(100)},
        blob: () => http.StreamedResponse(body.stream, 200),
      ).downloadFileWithin('save-1', maxBytes: 4);

      expect(result['too_large'], isTrue);
      expect(body.chunksSent, 3);
      expect(body.cancelled, isTrue);
    });

    final unusable = <String, Map<String, Object?>>{
      'no row is named': {},
      'the row names no size': {
        'metadata': {'id': 'save-1'},
      },
      'the size named is not a number': {'metadata': row('2')},
      'the size named is negative': {'metadata': row(-1)},
    };
    for (final MapEntry(key: what, value: named) in unusable.entries) {
      test('stops at the limit when $what', () async {
        final body = RunawayBody(2);

        final result = await service(
          named: named,
          blob: () => http.StreamedResponse(body.stream, 200),
        ).downloadFileWithin('save-1', maxBytes: 6);

        expect(result['too_large'], isTrue);
        // 2, 4, 6, then 8 bytes: the fourth chunk passes the limit of 6.
        expect(body.chunksSent, 4);
        expect(body.cancelled, isTrue);
      });
    }

    test('refuses a file announced larger without reading it', () async {
      final body = RunawayBody(2);

      final result = await service(
        named: {'metadata': row(4)},
        blob: () => http.StreamedResponse(body.stream, 200, contentLength: 5),
      ).downloadFileWithin('save-1', maxBytes: 100);

      expect(result['too_large'], isTrue);
      expect(body.chunksSent, 0);
      expect(body.cancelled, isTrue);
      expect(await blobAborted(), isTrue);
    });

    test('says a file was too large, with the row named for it, and not '
        'that the network failed', () async {
      final result = await service(
        named: {'metadata': row(2), 'revision': 5},
        blob: () => http.StreamedResponse(Stream.value(const [1, 2, 3]), 200),
      ).downloadFileWithin('save-1', maxBytes: 100);

      expect(result['success'], isFalse);
      expect(result['too_large'], isTrue);
      expect(result['network'], isFalse);
      expect(result['metadata'], row(2));
      expect(result.containsKey('data'), isFalse);
      expect(result.containsKey('status_code'), isFalse);
    });

    test('names no row for a file too large when the server named '
        'none', () async {
      final result = await service(
        named: {'metadata': 'not a row'},
        blob: () => http.StreamedResponse(Stream.value(const [1, 2, 3]), 200),
      ).downloadFileWithin('save-1', maxBytes: 2);

      expect(result['too_large'], isTrue);
      expect(result.containsKey('metadata'), isFalse);
    });

    test('keeps the signed address out of the message', () async {
      final result = await service(
        named: {'metadata': row(2)},
        blob: () => http.StreamedResponse(Stream.value(const [1, 2, 3]), 200),
      ).downloadFileWithin('save-1', maxBytes: 100);

      final message = result['message'] as String;
      expect(message, contains('2 bytes'));
      expect(message, isNot(contains('r2.test')));
      expect(message, isNot(contains('Signature')));
      expect(message, isNot(contains('s3cr3t')));
    });

    test('does not read the body of a signed address that refuses', () async {
      final body = RunawayBody(2);

      final result = await service(
        named: {'metadata': row(4)},
        blob: () => http.StreamedResponse(body.stream, 403),
      ).downloadFileWithin('save-1', maxBytes: 100);

      expect(result['success'], isFalse);
      expect(result.containsKey('too_large'), isFalse);
      expect(
        result['message'],
        'Network error: Exception: Failed to download from signed URL: 403',
      );
      expect(result['network'], isFalse);
      expect(body.chunksSent, 0);
      expect(body.cancelled, isTrue);
      expect(await blobAborted(), isTrue);
    });
  });

  group('a download without a limit', () {
    test('still reads a file larger than the size named for it', () async {
      final chunks = [for (var i = 0; i < 40; i++) List.filled(16 * 1024, i)];

      final result = await service(
        named: {'metadata': row(4)},
        blob: () => http.StreamedResponse(Stream.fromIterable(chunks), 200),
      ).downloadFile('save-1');

      expect(result['success'], isTrue);
      expect(result['data'], hasLength(40 * 16 * 1024));
      expect(result['metadata'], row(4));
    });

    test('still reads a file announced larger than the size named', () async {
      final result = await service(
        named: {'metadata': row(2)},
        blob: () => http.StreamedResponse(
          Stream.value(const [1, 2, 3]),
          200,
          contentLength: 3,
        ),
      ).downloadFile('save-1');

      expect(result['success'], isTrue);
      expect(result['data'], [1, 2, 3]);
    });

    test('still reads the body of a signed address that refuses', () async {
      var chunksRead = 0;
      Stream<List<int>> body() async* {
        for (var i = 0; i < 8; i++) {
          chunksRead++;
          yield List.filled(16 * 1024, 0x20);
        }
      }

      final result = await service(
        named: {'metadata': row(4)},
        blob: () => http.StreamedResponse(body(), 403),
      ).downloadFile('save-1');

      expect(result['success'], isFalse);
      expect(
        result['message'],
        'Network error: Exception: Failed to download from signed URL: 403',
      );
      expect(result.containsKey('too_large'), isFalse);
      expect(chunksRead, 8);
    });
  });
}
