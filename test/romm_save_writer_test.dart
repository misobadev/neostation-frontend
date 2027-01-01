import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:neostation/sync/engine/romm_save_transport.dart';
import 'package:neostation/sync/engine/save_transport.dart';
import 'package:neostation/utils/shown_device_name.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_romm_server.dart';

/// NEO-286: which NeoStation device wrote the version of a save RomM holds,
/// for "Which save do you want to use?".
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const limit = Duration(seconds: 5);
  const register = 'POST /api/devices';

  late FakeRommServer server;
  late RommService service;
  late FakeRommRow save;
  late FakeRommDevice other;
  late RommSaveTransport transport;
  late RemoteSave listed;

  setUp(() {
    FakeRommServer.installAs(installA);
    server = FakeRommServer();
    service = FakeRommServer.service();
    server.signIn(service);
    save = server.seed('Game.srm', utf8.encode('one'));
    other = server.addDevice(
      name: 'Device B',
      hostname: 'neostation-$installB',
      platform: 'android',
    );
  });

  tearDown(() => RommService.debugUseHttpClient(null));

  /// The requests, but for the question which account this is.
  List<String> asked() => [
    for (final line in server.lines)
      if (line != 'GET /api/users/me') line,
  ];

  /// Lists the save, as a launch does, on the connection there is now.
  Future<void> list() async {
    transport = RommSaveTransport(service);
    listed = (await transport.listGame(const RommGameRef(7))).saves.single;
    server.requests.clear();
  }

  Future<String?> writer({Duration within = limit}) async {
    await list();
    return transport.writerName(listed, limit: within);
  }

  test('is the one that holds the current version', () async {
    server.write(save, utf8.encode('two'), by: other.id);

    expect(await writer(), 'Device B');
    final line = 'GET /api/saves/${save.id}';
    final ours = server.devices.last.id;
    expect(server.sent(line).single.deviceId, ours);
    expect(asked(), unorderedEquals([register, line, 'GET /api/devices']));
  });

  test('has the name the player gave it in RomM', () async {
    server.write(save, utf8.encode('two'), by: other.id);
    other.name = 'Living room';

    expect(await writer(), 'Living room');
  });

  group('is not told', () {
    test('when no device holds the current version', () async {
      server
        ..write(save, utf8.encode('two'), by: other.id)
        ..write(save, utf8.encode('three'));

      expect(await writer(), isNull);
    });

    test('when this device wrote it', () async {
      server.write(save, utf8.encode('two'), by: await service.deviceId());

      expect(await writer(), isNull);
    });

    test('when two NeoStation devices hold it', () async {
      final third = server.addDevice(hostname: 'neostation-third');
      server.write(save, utf8.encode('two'), by: other.id);
      save.syncs[third.id] = true;

      expect(await writer(), isNull);
    });

    test('when this device and another hold it', () async {
      server.write(save, utf8.encode('two'), by: other.id);
      save.syncs[(await service.deviceId())!] = true;

      expect(await writer(), isNull);
    });

    for (final (what, client, hostname) in [
      ('another app', 'Other app', 'handheld'),
      ('another app with a host name like ours', 'Other app', 'neostation-x'),
      ('NeoStation under another host name', 'NeoStation', 'handheld'),
      ('no client', null, 'neostation-x'),
      ('no host name', 'NeoStation', null),
    ]) {
      test('when the device is $what', () async {
        final app = server.addDevice(
          name: 'App',
          client: client,
          hostname: hostname,
        );
        server.write(save, utf8.encode('two'), by: app.id);

        expect(await writer(), isNull);
      });
    }

    test('when the device has no name', () async {
      server.write(save, utf8.encode('two'), by: other.id);
      for (final name in [null, '', ' \n ', '\u200b']) {
        other.name = name;
        expect(await writer(), isNull, reason: '$name');
      }
    });
  });

  group('is about the version that was listed:', () {
    test('not told once another was written', () async {
      server.write(save, utf8.encode('two'), by: await service.deviceId());
      await list();
      server.write(save, utf8.encode('six'), by: other.id);

      expect(await transport.writerName(listed, limit: limit), isNull);
      await list();
      expect(await transport.writerName(listed, limit: limit), 'Device B');
    });

    test('not asked on another connection', () async {
      server.write(save, utf8.encode('two'), by: other.id);
      await list();
      server.signIn(service);

      expect(await transport.writerName(listed, limit: limit), isNull);
      expect(server.requests, isEmpty);
    });

    test('not asked of a state, whose id a save may have too', () async {
      server.write(save, utf8.encode('two'), by: other.id);
      await list();
      final state = RemoteSave(
        id: listed.id,
        kind: RemoteSaveKind.state,
        name: listed.name,
        size: listed.size,
        serverTime: listed.serverTime,
        hash: listed.hash,
        game: listed.game,
      );

      expect(await transport.writerName(state, limit: limit), isNull);
      expect(server.requests, isEmpty);
    });
  });

  test('another app that downloaded it doesn\'t hide who wrote it', () async {
    server.write(save, utf8.encode('two'), by: other.id);
    final app = server.addDevice(client: 'Other app', hostname: null);
    save.syncs[app.id] = true;

    expect(await writer(), 'Device B');
  });

  group('a failure is no name, and changes nothing for the connection:', () {
    setUp(() => server.write(save, utf8.encode('two'), by: other.id));

    Future<void> expectUnchanged() async {
      final device = await service.deviceId();
      final signIns = service.signIns;
      final account = service.account;
      expect(account, isNotNull);

      expect(await writer(), isNull);

      expect(service.signIns, signIns);
      expect(service.account, same(account));
      expect(service.playtimeSyncAvailable, isTrue);
      expect(service.playtimePullAvailable, isTrue);
      expect(await service.deviceId(), device);
    }

    for (final line in ['GET /api/saves/1', 'GET /api/devices']) {
      for (final (what, answer) in <(String, Object)>[
        ('a 403', FakeRommServer.error(403, 'Forbidden')),
        ('a 404', FakeRommServer.error(404, 'Save with ID 1 not found')),
        ('a server error', FakeRommServer.error(500, 'Server error')),
        ('a page', http.Response('<html></html>', 200)),
        ('another shape', http.Response('{"device_syncs": 5}', 200)),
        ('no answer', const SocketException('Connection refused')),
      ]) {
        test('$what for $line', () async {
          server.force(line, answer);
          await expectUnchanged();
        });
      }
    }

    test('an API key that may not read devices', () async {
      server.useKey(
        service,
        scopes: '$baseScopes $playtimeScopes devices.write',
      );
      await expectUnchanged();
    });

    test('our device deleted in RomM', () async {
      server.deleteDevice((await service.deviceId())!);
      await expectUnchanged();
    });
  });

  group('without a device of our own it isn\'t asked:', () {
    setUp(() => server.write(save, utf8.encode('two'), by: other.id));

    test('a RomM without devices', () async {
      server.hasDevices = false;

      expect(await writer(), isNull);
      expect(asked(), [register]);
    });

    test('no install id', () async {
      SharedPreferences.setMockInitialValues({installIdPref: 5});

      expect(await writer(), isNull);
      expect(server.requests, isEmpty);
    });

    test('RomM not reached', () async {
      server.force(register, const SocketException('Connection refused'));

      expect(await writer(), isNull);
      expect(asked(), [register]);
    });
  });

  group('answers within the limit', () {
    const short = Duration(milliseconds: 60);

    setUp(() => server.write(save, utf8.encode('two'), by: other.id));

    for (final slow in [register, 'GET /api/saves/1', 'GET /api/devices']) {
      test('when $slow never answers', () async {
        server.beforeAnswer = (r) =>
            r.line == slow ? Completer<void>().future : Future.value();
        final spent = Stopwatch()..start();

        expect(await writer(within: short), isNull);

        expect(spent.elapsed, lessThan(const Duration(seconds: 2)));
      });
    }

    test('and asks no more once it is past', () async {
      await list();
      final gate = Completer<void>();
      server.beforeAnswer = (r) =>
          r.line == register ? gate.future : Future.value();

      expect(await transport.writerName(listed, limit: short), isNull);
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));

      expect(asked(), [register]);
    });
  });

  test('a new connection meanwhile gets no name', () async {
    server.write(save, utf8.encode('two'), by: other.id);
    server.afterAnswer = (r) async {
      if (r.line != 'GET /api/devices') return;
      server.afterAnswer = null;
      server.signIn(service);
    };

    expect(await writer(), isNull);
  });

  test('the log never has the name', () async {
    server.write(save, utf8.encode('two'), by: other.id);
    LoggerService.instance.startCapture();
    await writer();
    server.force('GET /api/devices', http.Response('"Device B"', 200));
    await writer();
    final log = LoggerService.instance.takeCapture().join('\n');

    expect(log, contains('could not tell which device'));
    for (final secret in ['Device B', other.id, 'neostation-']) {
      expect(log, isNot(contains(secret)));
    }
  });

  test('a name to show is one short line', () {
    expect(shownDeviceName('Device B'), 'Device B');
    expect(shownDeviceName('  Device\n\tB  '), 'Device B');
    expect(shownDeviceName('Device\u202e B\u200b'), 'Device B');
    expect(shownDeviceName('x' * 40), 'x' * 40);
    expect(shownDeviceName('x' * 41), '${'x' * 39}…');
    expect(shownDeviceName('😀' * 41), '${'😀' * 39}…');
    for (final nothing in [
      null,
      5,
      '',
      ' ',
      '\u200d',
      '\u2066\u2069',
      '\u3164\u2800\u00ad',
      '\u{e0041}\u{e007f}',
    ]) {
      expect(shownDeviceName(nothing), isNull, reason: '$nothing');
    }
  });
}
