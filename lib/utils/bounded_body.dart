import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// A response body that is larger than its reader allows: it was not read
/// past [limit].
class BodyTooLargeException implements Exception {
  const BodyTooLargeException({required this.limit, this.announced});

  /// The most bytes the reader allowed.
  final int limit;

  /// The size the response's `Content-Length` announced, when that alone
  /// refused the body (nothing of it was read); null for a body that was
  /// counted past [limit] as it arrived.
  final int? announced;

  /// Names sizes only, never an address: a download's URL may be signed.
  @override
  String toString() => announced == null
      ? 'BodyTooLargeException: the body is larger than $limit bytes'
      : 'BodyTooLargeException: the body announces $announced bytes, more '
            'than $limit';
}

/// Reads [response]'s whole body, each chunk within [stallTimeout] of the
/// last (a body that stops arriving throws [TimeoutException]), and no more
/// than [maxBytes] of it when that is given.
///
/// With a limit, a `Content-Length` over it throws [BodyTooLargeException]
/// before any of the body is read, and a body that arrives longer than the
/// limit (no length announced, or a wrong one) throws as soon as the bytes
/// counted pass it, so nothing past the chunk that crossed the limit is
/// taken. A body of exactly [maxBytes] is read. A body refused either way is
/// given up, which closes its connection ([giveUpBody]).
///
/// The length of an encoded body (`Content-Encoding`) is not looked at: it
/// is the encoded one, while the client may already have decoded the bytes
/// that arrive here, so a small save could announce more than it holds. Such
/// a body is counted.
Future<Uint8List> readBodyWithin(
  http.StreamedResponse response, {
  required Duration stallTimeout,
  int? maxBytes,
}) async {
  if (maxBytes == null) {
    return http.ByteStream(response.stream.timeout(stallTimeout)).toBytes();
  }
  final announced = response.headers.containsKey('content-encoding')
      ? null
      : response.contentLength;
  if (announced != null && announced > maxBytes) {
    await giveUpBody(response);
    throw BodyTooLargeException(limit: maxBytes, announced: announced);
  }
  // Each chunk is copied: one can be a small view of a much larger network
  // buffer, which keeping the chunk itself would hold in memory, uncounted.
  final body = BytesBuilder();
  var count = 0;
  // Leaving the loop by throwing cancels the subscription before the error
  // reaches the caller.
  await for (final chunk in response.stream.timeout(stallTimeout)) {
    count += chunk.length;
    if (count > maxBytes) throw BodyTooLargeException(limit: maxBytes);
    body.add(chunk);
  }
  return body.toBytes();
}

/// Closes the connection of a [response] whose body nobody will read, unless
/// the body has already all arrived: the client may then use it again.
///
/// The body is listened to and cancelled at once: aborting the request does
/// not close the connection of a body never listened to, which then stays
/// open. Call it before the request's abort fires; after that, listening no
/// longer reaches the connection.
Future<void> giveUpBody(http.StreamedResponse response) =>
    response.stream.listen(null, onError: (_) {}).cancel();
