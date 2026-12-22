import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:neostation/utils/bounded_body.dart';

import 'support/runaway_body.dart';

void main() {
  const stall = Duration(seconds: 10);

  http.StreamedResponse answer(Stream<List<int>> body, {int? contentLength}) =>
      http.StreamedResponse(body, 200, contentLength: contentLength);

  Matcher tooLarge({required int limit, required int? announced}) => throwsA(
    isA<BodyTooLargeException>()
        .having((e) => e.limit, 'limit', limit)
        .having((e) => e.announced, 'announced', announced),
  );

  group('without a limit', () {
    test('the whole body is read, whatever its size', () async {
      final bytes = await readBodyWithin(
        answer(
          Stream.fromIterable([
            List.filled(70000, 1),
            List.filled(70000, 2),
            [3],
          ]),
        ),
        stallTimeout: stall,
      );

      expect(bytes, hasLength(140001));
      expect(bytes.first, 1);
      expect(bytes.last, 3);
    });

    test('a body that stops arriving times out', () async {
      final body = StreamController<List<int>>();
      addTearDown(body.close);
      body.add(const [1, 2, 3]);

      await expectLater(
        readBodyWithin(
          answer(body.stream),
          stallTimeout: const Duration(milliseconds: 100),
        ),
        throwsA(isA<TimeoutException>()),
      );
    });
  });

  group('with a limit', () {
    test('a body within it is read', () async {
      final bytes = await readBodyWithin(
        answer(
          Stream.fromIterable([
            [1, 2],
            [3],
          ]),
        ),
        stallTimeout: stall,
        maxBytes: 10,
      );

      expect(bytes, [1, 2, 3]);
    });

    test('a body of exactly the limit is read, announced or counted', () async {
      final announced = await readBodyWithin(
        answer(Stream.value(const [1, 2, 3, 4]), contentLength: 4),
        stallTimeout: stall,
        maxBytes: 4,
      );
      final counted = await readBodyWithin(
        answer(
          Stream.fromIterable([
            [1, 2],
            [3, 4],
          ]),
        ),
        stallTimeout: stall,
        maxBytes: 4,
      );

      expect(announced, [1, 2, 3, 4]);
      expect(counted, [1, 2, 3, 4]);
    });

    test('an announced length over it is refused before any of the body is '
        'read, and the body is given up', () async {
      final body = RunawayBody(4);

      await expectLater(
        readBodyWithin(
          answer(body.stream, contentLength: 11),
          stallTimeout: stall,
          maxBytes: 10,
        ),
        tooLarge(limit: 10, announced: 11),
      );

      expect(body.chunksSent, 0);
      expect(body.cancelled, isTrue);
    });

    test('a body with no announced length stops at the chunk that passes '
        'it, and is given up', () async {
      final body = RunawayBody(4);

      await expectLater(
        readBodyWithin(answer(body.stream), stallTimeout: stall, maxBytes: 10),
        tooLarge(limit: 10, announced: null),
      );

      // 4, 8, then 12 bytes: the third chunk passes the limit.
      expect(body.chunksSent, 3);
      expect(body.cancelled, isTrue);
    });

    test('a body longer than the length it announced stops at the chunk '
        'that passes the limit, and is given up', () async {
      final body = RunawayBody(4);

      await expectLater(
        readBodyWithin(
          answer(body.stream, contentLength: 5),
          stallTimeout: stall,
          maxBytes: 10,
        ),
        tooLarge(limit: 10, announced: null),
      );

      expect(body.chunksSent, 3);
      expect(body.cancelled, isTrue);
    });

    test('the length of an encoded body is not taken for its size', () async {
      http.StreamedResponse encoded(Stream<List<int>> body) =>
          http.StreamedResponse(
            body,
            200,
            // As the client gives it: the encoded length, the decoded bytes.
            contentLength: 24,
            headers: {'content-encoding': 'gzip'},
          );

      final bytes = await readBodyWithin(
        encoded(Stream.value(const [1, 2, 3, 4])),
        stallTimeout: stall,
        maxBytes: 4,
      );
      expect(bytes, [1, 2, 3, 4]);

      final body = RunawayBody(4);
      await expectLater(
        readBodyWithin(encoded(body.stream), stallTimeout: stall, maxBytes: 10),
        tooLarge(limit: 10, announced: null),
      );
      expect(body.chunksSent, 3);
      expect(body.cancelled, isTrue);
    });

    test('chunks are copied, not kept with the buffer they are part '
        'of', () async {
      final buffer = Uint8List(64);
      Stream<List<int>> chunks() async* {
        for (var i = 1; i <= 3; i++) {
          buffer[0] = i;
          yield Uint8List.sublistView(buffer, 0, 1);
        }
      }

      final bytes = await readBodyWithin(
        answer(chunks()),
        stallTimeout: stall,
        maxBytes: 3,
      );

      // A chunk kept as it came would read as the buffer does now.
      expect(bytes, [1, 2, 3]);
      expect(bytes.buffer.lengthInBytes, 3);
    });

    test('one byte past it is too many', () async {
      await expectLater(
        readBodyWithin(
          answer(Stream.value(const [1, 2, 3, 4, 5])),
          stallTimeout: stall,
          maxBytes: 4,
        ),
        tooLarge(limit: 4, announced: null),
      );
    });

    test(
      'a body that stops arriving still times out, and is given up',
      () async {
        var cancelled = false;
        final body = StreamController<List<int>>(
          onCancel: () => cancelled = true,
        );
        addTearDown(body.close);
        body.add(const [1, 2, 3]);

        await expectLater(
          readBodyWithin(
            answer(body.stream),
            stallTimeout: const Duration(milliseconds: 100),
            maxBytes: 10,
          ),
          throwsA(isA<TimeoutException>()),
        );

        expect(cancelled, isTrue);
      },
    );
  });

  test('the failure says sizes and nothing else', () {
    expect(
      '${const BodyTooLargeException(limit: 10)}',
      'BodyTooLargeException: the body is larger than 10 bytes',
    );
    expect(
      '${const BodyTooLargeException(limit: 10, announced: 11)}',
      'BodyTooLargeException: the body announces 11 bytes, more than 10',
    );
  });
}
