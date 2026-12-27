import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:neostation/services/neosync/neosync_http.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/utils/bounded_body.dart';

/// A server on this machine that answers every request with the same bytes
/// and keeps the connection open, as a server that keeps connections alive
/// does. It tells a test when the client closed one.
class _Server {
  _Server._(this._socket, String answer) {
    _socket.listen((client) {
      final closed = Completer<void>();
      _closed.add(closed);
      client.listen(
        (_) => client.add(latin1.encode(answer)),
        onError: (_) {},
        onDone: () {
          closed.complete();
          client.destroy();
        },
      );
      // A write to a connection the client has closed fails here.
      client.done.ignore();
    });
  }

  static Future<_Server> start(String answer) async => _Server._(
    await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
    answer,
  );

  final ServerSocket _socket;
  final List<Completer<void>> _closed = [];

  String get url => 'http://127.0.0.1:${_socket.port}';

  /// How many connections were opened.
  int get connections => _closed.length;

  /// Whether the client leaves no more than [most] connections open, given a
  /// moment to close them. Shorter than the 15 seconds a client keeps an
  /// idle connection for.
  Future<bool> leavesOpen(int most) async {
    final waited = Stopwatch()..start();
    while (_closed.where((c) => !c.isCompleted).length > most) {
      if (waited.elapsed > const Duration(seconds: 5)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    return true;
  }

  Future<void> stop() => _socket.close();
}

/// A download that gives a body up without reading it must close the
/// connection: aborting the request alone leaves the connection of a body
/// never listened to open, and a client that lives as long as the app would
/// collect them. Only a real client and a real connection show it, so this
/// file must not set up Flutter's test binding, which replaces the client.
void main() {
  const wait = Duration(seconds: 10);

  /// An answer whose `Content-Length` is far past any limit here, with a
  /// little of its body.
  const announcedLarge =
      'HTTP/1.1 200 OK\r\nContent-Length: 1000000\r\n\r\nabc';
  const refusal = 'HTTP/1.1 403 Forbidden\r\nContent-Length: 3\r\n\r\nabc';
  const refusalAnnouncedLarge =
      'HTTP/1.1 403 Forbidden\r\nContent-Length: 1000000\r\n\r\nabc';

  late http.Client client;

  setUp(() => client = IOClient(HttpClient()));
  tearDown(() {
    RommService.debugUseHttpClient(null);
    client.close();
  });

  Future<_Server> serve(String answer) async {
    final server = await _Server.start(answer);
    addTearDown(server.stop);
    return server;
  }

  group('NeoSync closes the connection of', () {
    Future<http.Response> read(_Server server) => readWithStallTimeout(
      client,
      'GET',
      Uri.parse(server.url),
      headerTimeout: wait,
      stallTimeout: wait,
      maxBytes: 10,
    );

    test('a file announced larger than the limit', () async {
      final server = await serve(announcedLarge);

      await expectLater(read(server), throwsA(isA<BodyTooLargeException>()));

      expect(server.connections, 1);
      expect(await server.leavesOpen(0), isTrue);
    });

    test('a signed address that refuses at length', () async {
      final server = await serve(refusalAnnouncedLarge);

      expect((await read(server)).statusCode, 403);

      expect(server.connections, 1);
      expect(await server.leavesOpen(0), isTrue);
    });

    test('a signed address that refuses, or uses it again', () async {
      final server = await serve(refusal);

      for (var i = 0; i < 3; i++) {
        expect((await read(server)).statusCode, 403);
      }

      // A short refusal has all arrived, so its connection may be kept for
      // the next request instead: one, never one for each refusal.
      expect(await server.leavesOpen(1), isTrue);
    });
  });

  group('RomM closes the connection of', () {
    Future<void> download(_Server server) {
      RommService.debugUseHttpClient(client);
      final svc = RommService()..configure(serverUrl: server.url, apiKey: 'k');
      return svc.downloadAssetByPathWithin('/api/raw/a.srm', maxBytes: 10);
    }

    test('a save announced larger than the limit', () async {
      final server = await serve(announcedLarge);

      await expectLater(
        download(server),
        throwsA(isA<BodyTooLargeException>()),
      );

      expect(server.connections, 1);
      expect(await server.leavesOpen(0), isTrue);
    });

    test('a refusal announced larger than is read of one', () async {
      final server = await serve(refusalAnnouncedLarge);

      await expectLater(
        download(server),
        throwsA(
          isA<RommException>().having((e) => e.statusCode, 'statusCode', 403),
        ),
      );

      expect(server.connections, 1);
      expect(await server.leavesOpen(0), isTrue);
    });
  });
}
