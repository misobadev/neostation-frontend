import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:path/path.dart' as p;

/// A 404 is RomM's own answer only when its body is RomM's JSON error
/// (`{"detail": …}`). A reverse proxy in front of a RomM that is restarting
/// answers 404 too, with a page of its own or nothing, and that says nothing
/// about the game asked for (NEO-315).
void main() {
  late Directory dir;
  late File save;

  RommService service() =>
      RommService()..configure(serverUrl: 'http://romm.test', apiKey: 'k');

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('romm_not_found_body');
    save = File(p.join(dir.path, 'Zelda.srm'));
    await save.writeAsString('SAVE');
  });

  tearDown(() async {
    RommService.debugUseHttpClient(null);
    await dir.delete(recursive: true);
  });

  void answer(String body, {String type = 'application/json'}) {
    RommService.debugUseHttpClient(
      MockClient(
        (request) async =>
            http.Response(body, 404, headers: {'content-type': type}),
      ),
    );
  }

  Future<RommException> getRomFails() async {
    try {
      await service().getRom(7);
    } on RommException catch (e) {
      return e;
    }
    fail('getRom should have thrown');
  }

  Future<RommException> uploadFails() async {
    try {
      await service().uploadSave(7, save);
    } on RommException catch (e) {
      return e;
    }
    fail('uploadSave should have thrown');
  }

  group('a 404 from RomM itself', () {
    test('for a game says so', () async {
      answer('{"detail": "Rom with id \'7\' not found"}');

      final e = await getRomFails();

      expect(e.statusCode, 404);
      expect(e.rommErrorBody, isTrue);
    });

    test('for a save created under a game says so', () async {
      answer('{"detail": "Rom with id \'7\' not found"}');

      final e = await uploadFails();

      expect(e.statusCode, 404);
      expect(e.rommErrorBody, isTrue);
    });
  });

  group('a 404 from something in front of RomM', () {
    for (final (what, body, type) in [
      (
        'a web page',
        '<html><body>404 page not found</body></html>',
        'text/html',
      ),
      ('plain text', '404 page not found', 'text/plain'),
      ('nothing', '', 'text/plain'),
      ('JSON without a detail', '{"error": "not found"}', 'application/json'),
      // FastAPI's own answer for a route it doesn't have, as an older RomM
      // or another app behind the same address would give it.
      ('an unknown route', '{"detail": "Not Found"}', 'application/json'),
    ]) {
      test('answering $what does not say so', () async {
        answer(body, type: type);

        expect((await getRomFails()).rommErrorBody, isFalse);
        expect((await uploadFails()).rommErrorBody, isFalse);
      });
    }
  });
}
