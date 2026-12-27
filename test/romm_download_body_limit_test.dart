import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/utils/bounded_body.dart';

import 'support/runaway_body.dart';

/// One of the two routes a save or state is downloaded by.
class _Route {
  const _Route(this.name, this.path, this.within, this.whole);

  final String name;

  /// The path the route requests.
  final String path;

  /// The download with a limit.
  final Future<Uint8List> Function(RommService svc, int maxBytes) within;

  /// The download without one, as today's sync calls it.
  final Future<Uint8List> Function(RommService svc) whole;
}

/// A save or state download read the whole body into memory before anything
/// compared its size with the size RomM listed, so a server that listed a
/// small save and sent far more made the app hold all of it. A download
/// given a limit stops reading once the body passes it. One given none reads
/// everything, as it always did.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const assetPath = '/api/raw/assets/saves/7/1/Game.srm';
  final routes = [
    _Route(
      'the asset route',
      assetPath,
      (svc, maxBytes) =>
          svc.downloadAssetByPathWithin(assetPath, maxBytes: maxBytes),
      (svc) => svc.downloadAssetByPath(assetPath),
    ),
    _Route(
      'the content route',
      '/api/saves/1/content',
      (svc, maxBytes) => svc.downloadSaveContentWithin(1, maxBytes: maxBytes),
      (svc) => svc.downloadSaveContent(1),
    ),
  ];

  RommService service({Duration? request, Duration? stall}) => RommService(
    assetRequestLimit: request ?? const Duration(seconds: 10),
    assetStallLimit: stall ?? const Duration(seconds: 10),
  )..configure(serverUrl: 'http://romm.test', apiKey: 'k');

  /// A password-grant connection whose cached token the server rejects, so
  /// a request is refreshed and sent a second time.
  RommService passwordService() => RommService()
    ..configure(
      serverUrl: 'http://romm.test',
      username: 'user',
      password: 'secret',
      accessToken: 'old',
      refreshToken: 'refresh',
    );

  /// Whether [request] was sent abortable and its abort has fired. That a
  /// real client then closes the connection is
  /// `download_connection_closed_test.dart`'s.
  Future<bool> aborted(http.BaseRequest? request) async {
    if (request is! http.Abortable) return false;
    final trigger = request.abortTrigger;
    if (trigger == null) return false;
    return trigger
        .then((_) => true)
        .timeout(const Duration(seconds: 1), onTimeout: () => false);
  }

  Matcher tooLarge({required int limit, required int? announced}) => throwsA(
    isA<BodyTooLargeException>()
        .having((e) => e.limit, 'limit', limit)
        .having((e) => e.announced, 'announced', announced),
  );

  tearDown(() => RommService.debugUseHttpClient(null));

  for (final route in routes) {
    group('${route.name}, with a limit:', () {
      test('a body within it is downloaded', () async {
        http.BaseRequest? sent;
        RommService.debugUseHttpClient(
          MockClient.streaming((request, _) async {
            sent = request;
            return http.StreamedResponse(
              Stream.fromIterable([
                [1, 2],
                [3],
              ]),
              200,
            );
          }),
        );

        final bytes = await route.within(service(), 3);

        expect(bytes, [1, 2, 3]);
        expect(sent?.url.path, route.path);
        expect(sent?.headers['Authorization'], 'Bearer k');
      });

      test('a body that keeps coming stops at the chunk that passes it, and '
          'its request is aborted', () async {
        http.BaseRequest? sent;
        final body = RunawayBody(4);
        RommService.debugUseHttpClient(
          MockClient.streaming((request, _) async {
            sent = request;
            return http.StreamedResponse(body.stream, 200);
          }),
        );

        await expectLater(
          route.within(service(), 10),
          tooLarge(limit: 10, announced: null),
        );

        // 4, 8, then 12 bytes: the third chunk passes the limit.
        expect(body.chunksSent, 3);
        expect(body.cancelled, isTrue);
        expect(await aborted(sent), isTrue);
      });

      test('a body announced larger is refused unread, and its request is '
          'aborted', () async {
        http.BaseRequest? sent;
        final body = RunawayBody(4);
        RommService.debugUseHttpClient(
          MockClient.streaming((request, _) async {
            sent = request;
            return http.StreamedResponse(body.stream, 200, contentLength: 11);
          }),
        );

        await expectLater(
          route.within(service(), 10),
          tooLarge(limit: 10, announced: 11),
        );

        expect(body.chunksSent, 0);
        expect(body.cancelled, isTrue);
        expect(await aborted(sent), isTrue);
      });

      test('a refusal with a body that keeps coming keeps its status, and no '
          'more than 64 KiB of the body is read', () async {
        http.BaseRequest? sent;
        final body = RunawayBody(16 * 1024);
        RommService.debugUseHttpClient(
          MockClient.streaming((request, _) async {
            sent = request;
            return http.StreamedResponse(body.stream, 500);
          }),
        );

        await expectLater(
          route.within(service(), 10),
          throwsA(
            isA<RommException>()
                .having((e) => e.message, 'message', 'Request failed (500)')
                .having((e) => e.statusCode, 'statusCode', 500)
                .having((e) => e.rommErrorBody, 'rommErrorBody', isFalse),
          ),
        );

        // Four chunks make 64 KiB; the fifth passes it.
        expect(body.chunksSent, 5);
        expect(body.cancelled, isTrue);
        expect(await aborted(sent), isTrue);
      });

      test('a refusal announced larger than 64 KiB keeps its status, and '
          'its body is not read', () async {
        final body = RunawayBody(4);
        RommService.debugUseHttpClient(
          MockClient.streaming(
            (request, _) async => http.StreamedResponse(
              body.stream,
              503,
              contentLength: 64 * 1024 + 1,
            ),
          ),
        );

        await expectLater(
          route.within(service(), 10),
          throwsA(
            isA<RommException>().having((e) => e.statusCode, 'statusCode', 503),
          ),
        );

        expect(body.chunksSent, 0);
        expect(body.cancelled, isTrue);
      });

      test('a refusal is reported as the download without a limit reports '
          'it', () async {
        final answers = <(int, String)>[
          (404, jsonEncode({'detail': 'Save with id 1 not found'})),
          (404, '<html>nginx</html>'),
          (401, jsonEncode({'detail': 'Invalid API key'})),
          (500, ''),
        ];
        for (final (status, body) in answers) {
          RommService.debugUseHttpClient(
            MockClient((request) async => http.Response(body, status)),
          );
          Object? unlimited;
          Object? limited;
          try {
            await route.whole(service());
          } catch (e) {
            unlimited = e;
          }
          try {
            await route.within(service(), 10);
          } catch (e) {
            limited = e;
          }

          final reason = '$status $body';
          expect(unlimited, isA<RommException>(), reason: reason);
          expect(limited, isA<RommException>(), reason: reason);
          final a = unlimited! as RommException;
          final b = limited! as RommException;
          expect(b.message, a.message, reason: reason);
          expect(b.statusCode, a.statusCode, reason: reason);
          expect(b.kind, a.kind, reason: reason);
          expect(b.rommErrorBody, a.rommErrorBody, reason: reason);
        }
      });

      test('a rejected token is refreshed and the download sent again, held '
          'to the limit both times', () async {
        final tokens = <String?>[];
        final first = RunawayBody(16 * 1024);
        RommService.debugUseHttpClient(
          MockClient.streaming((request, body) async {
            await body.drain<void>();
            if (request.url.path == '/api/token') {
              return http.StreamedResponse(
                Stream.value(
                  utf8.encode(
                    jsonEncode({'access_token': 'new', 'expires': 3600}),
                  ),
                ),
                200,
              );
            }
            tokens.add(request.headers['Authorization']);
            if (request.headers['Authorization'] == 'Bearer old') {
              return http.StreamedResponse(first.stream, 401);
            }
            return http.StreamedResponse(Stream.value(const [1, 2, 3]), 200);
          }),
        );

        final bytes = await route.within(passwordService(), 3);

        expect(bytes, [1, 2, 3]);
        expect(tokens, ['Bearer old', 'Bearer new']);
        // The rejection's body was given up past 64 KiB, not read for good.
        expect(first.chunksSent, 5);
        expect(first.cancelled, isTrue);
      });

      test('a retried download that is too large still fails as too '
          'large', () async {
        RommService.debugUseHttpClient(
          MockClient.streaming((request, body) async {
            await body.drain<void>();
            if (request.url.path == '/api/token') {
              return http.StreamedResponse(
                Stream.value(utf8.encode(jsonEncode({'access_token': 'new'}))),
                200,
              );
            }
            if (request.headers['Authorization'] == 'Bearer old') {
              return http.StreamedResponse(const Stream.empty(), 401);
            }
            return http.StreamedResponse(Stream.value(const [1, 2, 3, 4]), 200);
          }),
        );

        await expectLater(
          route.within(passwordService(), 3),
          tooLarge(limit: 3, announced: null),
        );
      });

      test('a body that stops arriving fails as timed out, within the asset '
          'stall limit, and its request is aborted', () async {
        http.BaseRequest? sent;
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );
        addTearDown(body.close);
        RommService.debugUseHttpClient(
          MockClient.streaming((request, _) async {
            sent = request;
            body.add(const [1]);
            return http.StreamedResponse(body.stream, 200);
          }),
        );

        await expectLater(
          route.within(service(stall: const Duration(milliseconds: 150)), 10),
          throwsA(
            isA<RommException>()
                .having((e) => e.message, 'message', 'Request timed out')
                .having((e) => e.kind, 'kind', RommFailure.timeout),
          ),
        );

        expect(cancelled, isTrue);
        expect(await aborted(sent), isTrue);
      }, timeout: const Timeout(Duration(seconds: 15)));
    });

    group('${route.name}, without a limit:', () {
      test('a body of any size is still read whole', () async {
        // Far more than any size a listing gave: nothing here knows one.
        final chunks = [for (var i = 0; i < 40; i++) List.filled(16 * 1024, i)];
        RommService.debugUseHttpClient(
          MockClient.streaming(
            (request, _) async =>
                http.StreamedResponse(Stream.fromIterable(chunks), 200),
          ),
        );

        final bytes = await route.whole(service());

        expect(bytes, hasLength(40 * 16 * 1024));
        expect(bytes.first, 0);
        expect(bytes.last, 39);
      });

      test('a refusal\'s body is still read whole', () async {
        // RomM's JSON error after a megabyte of padding, in 16 KiB chunks.
        var chunksRead = 0;
        Stream<List<int>> body() async* {
          for (var i = 0; i < 64; i++) {
            chunksRead++;
            yield List.filled(16 * 1024, 0x20);
          }
          chunksRead++;
          yield utf8.encode(jsonEncode({'detail': 'Save gone'}));
        }

        RommService.debugUseHttpClient(
          MockClient.streaming(
            (request, _) async => http.StreamedResponse(body(), 404),
          ),
        );

        Object? error;
        try {
          await route.whole(service());
        } catch (e) {
          error = e;
        }

        expect(error, isA<RommException>());
        expect((error! as RommException).statusCode, 404);
        expect(chunksRead, 65);
        // Only the content route reads a refusal for RomM's own error.
        expect(
          (error as RommException).rommErrorBody,
          route.path == '/api/saves/1/content',
        );
      });
    });
  }

  test('a limited asset download on another origin is refused before '
      'anything is sent', () async {
    final requests = <http.BaseRequest>[];
    RommService.debugUseHttpClient(
      MockClient.streaming((request, _) async {
        requests.add(request);
        return http.StreamedResponse(Stream.value(const [1]), 200);
      }),
    );

    await expectLater(
      service().downloadAssetByPathWithin(
        'https://other.test/raw/x.srm',
        maxBytes: 10,
      ),
      throwsA(
        isA<RommException>().having(
          (e) => e.message,
          'message',
          'Asset is not on the configured RomM server',
        ),
      ),
    );

    expect(requests, isEmpty);
  });
}
