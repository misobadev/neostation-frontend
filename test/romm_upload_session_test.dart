import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/services/romm_service.dart';

/// An upload begun on one connection never sends another connection's
/// credentials.
///
/// The upload's address is fixed when it starts, but its headers are read
/// only once the file's length is known. A `configure` landing while the
/// length is read would otherwise send the new connection's token to the
/// old server.
void main() {
  late Directory tmp;
  late List<http.BaseRequest> sent;
  late RommService service;
  late File save;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('romm_upload_session');
    save = File(p.join(tmp.path, 'Game.srm'))..writeAsBytesSync([1, 2, 3]);
    sent = [];
    RommService.debugUseHttpClient(
      MockClient((request) async {
        sent.add(request);
        return http.Response(
          '{"id": 1, "rom_id": 7, "file_name": "Game.srm", '
          '"file_size_bytes": 3}',
          201,
        );
      }),
    );
    service = RommService()
      ..configure(serverUrl: 'https://old.test', apiKey: 'old-key');
  });

  tearDown(() async {
    RommService.debugUseHttpClient(null);
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  /// [save], with a `configure` to another server while its length is read.
  File reconfiguredWhileMeasured() => _OnLength(
    save,
    () => service.configure(serverUrl: 'https://new.test', apiKey: 'new-key'),
  );

  test(
    'a configure while a create measures its file stops the upload',
    () async {
      await expectLater(
        service.uploadSave(7, reconfiguredWhileMeasured()),
        throwsA(isA<RommException>()),
      );

      expect(sent, isEmpty);
    },
  );

  test(
    'a configure while an update measures its file stops the upload',
    () async {
      await expectLater(
        service.updateState(4, reconfiguredWhileMeasured()),
        throwsA(isA<RommException>()),
      );

      expect(sent, isEmpty);
    },
  );

  test('an upload on an unchanged connection is sent as before', () async {
    final asset = await service.uploadSave(7, save);

    expect(asset.id, 1);
    expect(sent.single.url.host, 'old.test');
    expect(sent.single.headers['Authorization'], 'Bearer old-key');
  });
}

/// [inner], calling [onLength] once its length is known.
class _OnLength implements File {
  _OnLength(this._inner, this._onLength);

  final File _inner;
  final void Function() _onLength;

  @override
  String get path => _inner.path;

  @override
  Future<int> length() async {
    final n = await _inner.length();
    _onLength();
    return n;
  }

  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      _inner.openRead(start, end);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
