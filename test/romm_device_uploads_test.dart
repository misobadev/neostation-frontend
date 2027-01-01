import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/romm_save_transport.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:path/path.dart' as p;

import 'support/fake_romm_server.dart';

/// NEO-286: the save sync engine's uploads name this install's RomM device.
///
/// RomM answers 404 both for a device it doesn't know and for a save that is
/// gone. Taking the first for the second would have the engine treat the
/// player's save as deleted on the server.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const register = 'POST /api/devices';
  const game = RommGameRef(7);

  late FakeRommServer server;
  late RommService service;
  late RommSaveTransport transport;
  late Directory dir;

  setUp(() async {
    FakeRommServer.installAs(installA);
    server = FakeRommServer();
    service = FakeRommServer.service();
    server.signIn(service);
    transport = RommSaveTransport(service);
    dir = await Directory.systemTemp.createTemp('romm_device_uploads');
  });

  tearDown(() async {
    RommService.debugUseHttpClient(null);
    await dir.delete(recursive: true);
  });

  Future<File> local(String name, String text) =>
      File(p.join(dir.path, name)).writeAsString(text);

  /// Every request that sent a file: its device, and the file's text.
  List<(String?, String)> sent() => [
    for (final r in server.requests)
      if (r.headers['content-type']?.startsWith('multipart/') ?? false)
        (
          r.deviceId,
          RegExp('<<(.*)>>').firstMatch(utf8.decode(r.body))!.group(1)!,
        ),
  ];

  Matcher failed(SaveTransportFailureReason reason) =>
      isA<SaveWriteFailed>().having((r) => r.failure.reason, 'reason', reason);

  /// Each of the four ways a file goes up. [line] is its request.
  final ways = [
    for (final kind in RemoteSaveKind.values) ...[
      (
        what: 'creating a ${kind.name}',
        kind: kind,
        line: 'POST /api/${kind.name}s',
        creates: true,
      ),
      (
        what: 'updating a ${kind.name}',
        kind: kind,
        line: 'PUT /api/${kind.name}s/1',
        creates: false,
      ),
    ],
  ];

  for (final way in ways) {
    group('${way.what}:', () {
      final name = 'Game.${way.kind.name}';

      /// Uploads `<<new>>`, over row 1 when updating.
      Future<SaveWriteResult> upload() async {
        final file = await local(name, '<<new>>');
        if (way.creates) return transport.create(game, way.kind, file);
        final base = (await transport.listGame(game)).saves.single;
        return transport.update(base, file);
      }

      setUp(() {
        if (way.creates) return;
        server.seed(
          name,
          utf8.encode('<<old>>'),
          isState: way.kind == RemoteSaveKind.state,
        );
      });

      void expectUp(SaveWriteResult result) {
        expect(result, isA<SaveWritten>());
        expect(utf8.decode(server.rows.single.bytes), '<<new>>');
      }

      test('names this device', () async {
        expectUp(await upload());

        expect(sent(), [(server.devices.single.id, 'new')]);
        expect(server.rows.single.syncs, {server.devices.single.id: true});
      });

      test('registers before the listing it is checked with', () async {
        await upload();

        final lines = server.lines;
        final listed = lines.lastIndexOf('GET /api/${way.kind.name}s');
        expect(lines.indexOf(register), lessThan(listed));
        expect(lines.indexOf(way.line), listed + 1);
      });

      test('a device deleted in RomM leaves this upload without one, and the '
          'next registers again', () async {
        final old = (await service.deviceId())!;
        server.deleteDevice(old);

        expectUp(await upload());

        // At once: registering in between would give others time to write.
        expect(server.sent(register), hasLength(1));
        expect(sent(), [(old, 'new'), (null, 'new')]);
        expect(await service.deviceId(), server.devices.single.id);
        expect(server.devices.single.id, isNot(old));
      });

      test('a device RomM never knows is registered again once, and then '
          'never', () async {
        // It gives an id and then denies it.
        for (var i = 0; i < 2; i++) {
          server.force(register, http.Response('{"device_id": "ghost"}', 201));
        }

        for (var i = 0; i < 3; i++) {
          final id = await service.deviceId();
          expect(id, i < 2 ? 'ghost' : isNull);
          if (way.creates) server.rows.clear();
          expectUp(await upload());
        }

        expect(server.sent(register), hasLength(2));
        expect(sent(), [
          for (var i = 0; i < 2; i++) ...[('ghost', 'new'), (null, 'new')],
          (null, 'new'),
        ]);
      });

      test('an unknown device is forgotten though the upload fails '
          'after', () async {
        final old = (await service.deviceId())!;
        server
          ..force(
            way.line,
            FakeRommServer.error(404, 'Device with ID $old not found'),
          )
          ..force(way.line, FakeRommServer.error(500, 'Server error'));

        expect(await upload(), failed(SaveTransportFailureReason.server));

        await service.deviceId();
        expect(server.sent(register), hasLength(2));
      });

      test('a refusal is tried without the device again while that hasn\'t '
          'been refused too', () async {
        server
          ..useKey(service)
          ..force(way.line, FakeRommServer.error(403, 'Forbidden'))
          ..force(way.line, FakeRommServer.error(500, 'Server error'))
          ..force(way.line, FakeRommServer.error(403, 'Forbidden'));
        transport = RommSaveTransport(service);

        expect(await upload(), failed(SaveTransportFailureReason.server));
        expectUp(await upload());

        expect(sent(), hasLength(4));
      });

      test('an upload refused for another reason keeps the device', () async {
        server.useKey(
          service,
          scopes: allScopes.replaceFirst(' assets.write', ''),
        );
        transport = RommSaveTransport(service);

        expect(await upload(), failed(SaveTransportFailureReason.auth));

        expect(sent(), hasLength(2));
        expect(await service.deviceId(), server.devices.single.id);

        // The device isn't to blame, so it isn't left out again.
        expect(await upload(), failed(SaveTransportFailureReason.auth));
        expect(sent(), hasLength(3));
      });

      test('a refused device leaves it, and what follows, without '
          'one', () async {
        final id = await service.deviceId();
        // The permission is taken away.
        server.allowed.remove('devices.write');
        for (final scopes in server.tokens.values) {
          scopes.remove('devices.write');
        }

        expectUp(await upload());

        // Refused, and refused once more after signing in again.
        expect(sent(), [(id, 'new'), (id, 'new'), (null, 'new')]);
        server.requests.clear();
        expect(await service.deviceId(), isNull);
        expect(server.requests, isEmpty);
      });

      test('not reaching RomM to register uploads without a device', () async {
        server.force(register, const SocketException('Connection refused'));

        expectUp(await upload());

        expect(sent(), [(null, 'new')]);
      });

      test('a RomM without devices is sent none', () async {
        server.hasDevices = false;

        expectUp(await upload());

        expect(sent(), [(null, 'new')]);
      });

      test('a 404 for the game or row itself keeps its meaning, once it is '
          'the same without a device', () async {
        final id = await service.deviceId();
        for (var i = 0; i < 2; i++) {
          server.force(
            way.line,
            FakeRommServer.error(404, 'Save with ID 1 not found'),
          );
        }

        final result = await upload();

        expect(
          result,
          way.creates
              ? failed(SaveTransportFailureReason.notFound)
              : isA<SaveWriteMissing>(),
        );
        expect(sent(), [(id, 'new'), (null, 'new')]);
        expect(await service.deviceId(), id, reason: 'RomM knows it');
      });

      test('an unknown device told in other words is no missing '
          'save', () async {
        final id = await service.deviceId();
        server.force(way.line, FakeRommServer.error(404, 'Unknown device'));

        expectUp(await upload());

        expect(sent(), [(id, 'new'), (null, 'new')]);
      });

      test('a 404 that isn\'t RomM\'s is no missing save', () async {
        final id = await service.deviceId();
        server.force(way.line, http.Response('No route for $id', 404));

        expect(await upload(), failed(SaveTransportFailureReason.server));
        expect(sent(), hasLength(1));
      });

      test('after the device is sorted out, a save that is gone is '
          'still gone', () async {
        final old = (await service.deviceId())!;
        server
          ..deleteDevice(old)
          ..force(
            way.line,
            FakeRommServer.error(404, 'Device with ID $old not found'),
          );
        for (var i = 0; i < 2; i++) {
          server.force(
            way.line,
            FakeRommServer.error(404, 'Save with ID 1 not found'),
          );
        }

        final result = await upload();

        expect(
          result,
          way.creates
              ? failed(SaveTransportFailureReason.notFound)
              : isA<SaveWriteMissing>(),
        );
      });

      for (final (moment, at) in [
        ('registering', register),
        ('uploading', way.line),
      ]) {
        test('a new connection while $moment stops it, and sends the new one '
            'nothing', () async {
          server.afterAnswer = (r) async {
            if (r.line != at) return;
            server.afterAnswer = null;
            // The old id is unknown to the new account.
            server
              ..devices.clear()
              ..signIn(service);
            server.requests.clear();
          };
          if (at == way.line) {
            server.force(register, http.Response('{"device_id": "old"}', 201));
          }

          final result = await upload();

          expect(result, failed(SaveTransportFailureReason.connectionChanged));
          expect(server.requests, isEmpty);
          expect(
            await service.deviceId(),
            isNotNull,
            reason: 'the old connection\'s trouble is not the new one\'s',
          );
        });
      }

      test('on a connection since replaced sends nothing', () async {
        final file = await local(name, '<<new>>');
        final base = way.creates
            ? null
            : (await transport.listGame(game)).saves.single;
        server.signIn(service);
        server.requests.clear();

        final result = base == null
            ? await transport.create(game, way.kind, file)
            : await transport.update(base, file);

        expect(result, failed(SaveTransportFailureReason.connectionChanged));
        expect(server.requests, isEmpty);
      });

      test('an id sorted out on a connection since replaced doesn\'t cost the '
          'new one its device', () async {
        for (final refusal in [
          FakeRommServer.error(403, 'Forbidden'),
          FakeRommServer.error(404, 'Unknown device'),
        ]) {
          server.useKey(service);
          transport = RommSaveTransport(service);
          server.requests.clear();
          if (way.creates) server.rows.clear();
          await service.deviceId();
          server
            ..force(way.line, refusal)
            ..afterAnswer = (r) async {
              if (r.line != way.line) return;
              server.afterAnswer = null;
              server.signIn(service);
            };

          await upload();

          expect(sent(), hasLength(2));
          final now = await service.deviceId();
          expect(now, server.devices.single.id);
          server.requests.clear();
          expect(await service.deviceId(), now);
          expect(server.requests, isEmpty, reason: 'still registered');
        }
      });

      test('reads the file afresh for each attempt', () async {
        final old = (await service.deviceId())!;
        server
          ..deleteDevice(old)
          ..afterAnswer = (r) async {
            if (r.line == way.line) await local(name, '<<newer>>');
          };

        await upload();

        expect(sent().map((s) => s.$2), ['new', 'newer']);
      });
    });
  }

  test('uploads at once of a device deleted in RomM all go up, and it is '
      'registered again once', () async {
    server.deleteDevice((await service.deviceId())!);
    Future<void> uploadThree(String round) async {
      final files = [
        for (var i = 0; i < 3; i++) await local('$round$i.srm', '<<$round$i>>'),
      ];
      final results = await Future.wait([
        for (final file in files)
          transport.create(game, RemoteSaveKind.save, file),
      ]);
      expect(results, everyElement(isA<SaveWritten>()));
    }

    await uploadThree('a');
    await uploadThree('b');

    expect(server.rows, hasLength(6));
    expect(server.sent(register), hasLength(2));
    expect(server.devices, hasLength(1));
    expect([
      for (final row in server.rows.skip(3)) row.syncs.keys.single,
    ], everyElement(server.devices.single.id));
  });

  group('a failure for the device', () {
    test('is never a missing save, whoever maps it', () {
      final failure = RommSaveTransport.failureOf(
        RommException(
          'Update failed (404)',
          statusCode: 404,
          rommErrorBody: true,
          unknownDevice: true,
        ),
      );

      expect(failure.reason, SaveTransportFailureReason.server);
    });

    Future<RommException> refusal(String detail, {String? deviceId}) async {
      server.force('PUT /api/saves/1', FakeRommServer.error(404, detail));
      final file = await local('Game.srm', '<<x>>');
      try {
        await service.updateSave(1, file, deviceId: deviceId);
      } on RommException catch (e) {
        return e;
      }
      fail('the update should have failed');
    }

    test('is told by the id that was sent', () async {
      expect(
        (await refusal(
          'Device with ID dev-1 not found',
          deviceId: 'dev-1',
        )).unknownDevice,
        isTrue,
      );
      expect(
        (await refusal(
          'Device with ID dev-2 not found',
          deviceId: 'dev-1',
        )).unknownDevice,
        isFalse,
      );
      expect(
        (await refusal(
          'Save with ID 1 not found',
          deviceId: 'dev-1',
        )).unknownDevice,
        isFalse,
      );
      expect(
        (await refusal('Device with ID dev-1 not found')).unknownDevice,
        isFalse,
        reason: 'none was sent',
      );
      server.force(
        'PUT /api/saves/1',
        http.Response('{"detail": [{"input": "dev-1"}]}', 404),
      );
      await expectLater(
        service.updateSave(
          1,
          await local('Game.srm', '<<x>>'),
          deviceId: 'dev-1',
        ),
        throwsA(
          isA<RommException>().having(
            (e) => e.unknownDevice,
            'unknown',
            isFalse,
          ),
        ),
      );
    });
  });

  test('an update without a device asks as it always did', () async {
    server.seed('Game.srm', utf8.encode('<<old>>'));

    await service.updateSave(1, await local('Game.srm', '<<new>>'));

    expect(
      server.requests.single.uri.toString(),
      'http://romm.test/api/saves/1',
    );
  });

  test('fetching and deleting name no device', () async {
    server.seed('Game.srm', utf8.encode('<<old>>'));
    final save = (await transport.listGame(game)).saves.single;
    await expectLater(
      transport.fetch(save),
      throwsA(isA<SaveTransportFailure>()),
    );
    await transport.delete(save);

    expect(server.requests.map((r) => r.deviceId).toSet(), {null});
    expect(server.sent(register), isEmpty);
  });
}
