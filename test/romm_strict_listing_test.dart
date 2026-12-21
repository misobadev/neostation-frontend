import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/services/romm_service.dart';

/// The strict save and state listings the save sync engine reads.
///
/// The engine infers "deleted on the server" from a row a complete listing
/// lacks, so a listing it can't trust must fail rather than come back short:
/// an answer that isn't a list of rows, a page of a longer list, or rows that
/// can't be told apart or belong to another game.
void main() {
  tearDown(() => RommService.debugUseHttpClient(null));

  RommService service() =>
      RommService(listingRetryWait: Duration.zero)
        ..configure(serverUrl: 'https://romm.test', apiKey: 'test');

  /// Answers every request with [body] (JSON-encoded unless a String) and
  /// [status]; returns the paths asked for.
  List<String> serve(Object body, {int status = 200}) {
    final paths = <String>[];
    RommService.debugUseHttpClient(
      MockClient((request) async {
        paths.add('${request.url.path}?${request.url.query}');
        return http.Response(body is String ? body : jsonEncode(body), status);
      }),
    );
    return paths;
  }

  Map<String, Object?> row(int? id, {int? romId = 1, String name = 'G.srm'}) =>
      {'id': ?id, 'rom_id': romId, 'file_name': name, 'file_size_bytes': 3};

  Matcher notRomm() => throwsA(
    isA<RommException>().having((e) => e.kind, 'kind', RommFailure.notRomm),
  );

  group('a listing is read', () {
    test('from a JSON list of rows', () async {
      final paths = serve([row(1), row(2, name: 'G.sav')]);

      final saves = await service().listSavesStrict(romId: 1);

      expect(saves.map((a) => a.id), [1, 2]);
      expect(saves.every((a) => !a.isState), isTrue);
      expect(paths, ['/api/saves?rom_id=1']);
    });

    test('of states, as states', () async {
      final paths = serve([row(4, name: 'G.state')]);

      final states = await service().listStatesStrict(romId: 1);

      expect(states.single.isState, isTrue);
      expect(paths, ['/api/states?rom_id=1']);
    });

    test('of the whole library, any game\'s rows', () async {
      final paths = serve([row(1, romId: 1), row(2, romId: 9)]);

      final saves = await service().listAllSavesStrict();

      expect(saves.map((a) => a.romId), [1, 9]);
      expect(paths, ['/api/saves?']);
    });

    test('from an envelope that holds every row', () async {
      serve({
        'items': [row(1), row(2)],
        'total': 2,
      });

      expect(await service().listSavesStrict(romId: 1), hasLength(2));
    });

    test('after one server error, as the lenient listing is', () async {
      var calls = 0;
      RommService.debugUseHttpClient(
        MockClient((request) async {
          if (calls++ == 0) return http.Response('error', 500);
          return http.Response(jsonEncode([row(1)]), 200);
        }),
      );

      expect(await service().listSavesStrict(romId: 1), hasLength(1));
      expect(calls, 2);
    });
  });

  group('a listing fails', () {
    test('when it is an object without rows', () async {
      serve(<String, Object>{});
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when it is a page of a longer list', () async {
      serve({
        'items': [row(1)],
        'total': 2,
      });
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when an envelope does not say how many rows there are', () async {
      serve({
        'items': [row(1)],
      });
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when it is not JSON', () async {
      serve('<html>login</html>');
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when a row is not an object', () async {
      serve([row(1), 'odd']);
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when a row has no id', () async {
      serve([row(1), row(null)]);
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when a row\'s id is 0', () async {
      serve([row(0)]);
      await expectLater(service().listStatesStrict(romId: 1), notRomm());
    });

    test('when a row\'s id is not a number', () async {
      serve([
        {...row(1), 'id': 'x'},
      ]);
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when two rows share an id', () async {
      serve([row(3), row(3, name: 'G.sav')]);
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when a row belongs to another game', () async {
      serve([row(1), row(2, romId: 2)]);
      await expectLater(service().listSavesStrict(romId: 1), notRomm());
    });

    test('when a row of a game\'s listing names no game', () async {
      serve([row(1, romId: null)]);
      await expectLater(service().listStatesStrict(romId: 1), notRomm());
    });

    test('when the server refuses, with its status', () async {
      serve('{"detail": "Rom with id \'1\' not found"}', status: 404);
      await expectLater(
        service().listSavesStrict(romId: 1),
        throwsA(
          isA<RommException>()
              .having((e) => e.statusCode, 'statusCode', 404)
              .having((e) => e.rommErrorBody, 'rommErrorBody', isTrue),
        ),
      );
    });
  });

  test('the lenient listing still reads what it always has', () async {
    serve({
      'items': [row(1)],
      'total': 5,
    });

    expect(await service().listSaves(romId: 1), hasLength(1));
  });
}
