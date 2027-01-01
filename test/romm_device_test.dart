import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/romm_play_session.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_repository.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/romm_playtime_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';
import 'support/fake_romm_server.dart';

/// NEO-286: NeoStation registers with a RomM server as a device, and its play
/// sessions carry that device.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const register = 'POST /api/devices';
  const signIn = 'POST /api/token';
  const usersMe = 'GET /api/users/me';
  const push = 'POST /api/play-sessions';
  const beforeUpdate = '$baseScopes $playtimeScopes devices.read';

  late FakeRommServer server;
  late RommService service;

  setUp(() {
    FakeRommServer.installAs(installA);
    server = FakeRommServer();
    service = FakeRommServer.service();
    server.signIn(service);
  });

  tearDown(() => RommService.debugUseHttpClient(null));

  /// The requests, but for the question which account this is.
  List<String> asked() => [
    for (final line in server.lines)
      if (line != usersMe) line,
  ];

  Matcher failsAs(RommFailure kind) =>
      throwsA(isA<RommException>().having((e) => e.kind, 'kind', kind));

  final connectionChanged = throwsA(
    isA<RommException>().having(
      (e) => e.message,
      'message',
      'Connection changed',
    ),
  );

  RommPlaySession session([int hour = 10]) => RommPlaySession(
    romId: 7,
    startTime: DateTime.utc(2026, 12, 1, hour),
    endTime: DateTime.utc(2026, 12, 1, hour, 10),
    durationMs: 600000,
  );

  group('registering', () {
    test('sends the name, platform, client and host name, and nothing '
        'else', () async {
      server.account['created_at'] = '2026-01-01T10:47:33+00:00';
      final id = await service.deviceId();

      expect(id, server.devices.single.id);
      expect(server.sent(register).single.json, {
        'name': 'Device A',
        'platform': 'linux',
        'client': 'NeoStation',
        // Worked out by hand. Another one makes every install a new device.
        'hostname': 'neostation-39548051329e20e022ad12831ad2314d',
      });
    });

    test('has a host name of its own for every install and account, and the '
        'same one wherever the server is', () async {
      Future<String?> host() async {
        server.devices.clear();
        await service.deviceId();
        return server.devices.single.hostname;
      }

      final first = await host();
      service.configure(
        serverUrl: 'http://elsewhere.test',
        username: 'player',
        password: 'secret',
      );
      expect(await host(), first);
      // A RomM 4 in another time zone gave the time without its offset.
      for (final shifted in [
        '2026-01-01T09:00:00',
        '2025-12-31T18:15:00+00:00',
      ]) {
        server
          ..account['created_at'] = shifted
          ..signIn(service);
        expect(await host(), first, reason: shifted);
      }

      final hosts = {first};
      for (final account in <Map<String, Object?>>[
        {'id': 2, 'created_at': '2026-01-01T00:00:00+00:00'},
        {'id': 1, 'created_at': '2026-02-01T00:00:07+00:00'},
      ]) {
        server
          ..account = account
          ..signIn(service);
        hosts.add(await host());
      }
      FakeRommServer.installAs(installB);
      server.signIn(service);
      hosts.add(await host());

      expect(hosts, hasLength(4));
      for (final host in hosts) {
        expect(host, matches(RegExp(r'^neostation-[0-9a-f]{32}$')));
      }
    });

    test('asks which account this is only when that isn\'t known', () async {
      await service.deviceId();
      expect(server.lines, [usersMe, register]);

      server.signIn(service);
      await service.verifyStoredConnection();
      server.requests.clear();
      await service.deviceId();
      expect(server.lines, [register]);
    });

    test('is asked once a connection', () async {
      final id = await service.deviceId();

      expect(await service.deviceId(), id);
      expect(asked(), [register]);
    });

    test('gives the same device on the next connection, with the name the '
        'player gave it', () async {
      final id = await service.deviceId();
      server.devices.single.name = 'Living room';

      server.signIn(service);

      expect(await service.deviceId(), id);
      expect(server.sent(register), hasLength(2));
      expect(server.devices.single.name, 'Living room');
    });

    test('is a new device once the player has deleted the last one', () async {
      final id = await service.deviceId();
      server.deleteDevice(id!);
      server.signIn(service);

      final again = await service.deviceId();

      expect(again, isNotNull);
      expect(again, isNot(id));
    });

    test('is shared by callers at the same time', () async {
      final ids = await Future.wait([
        service.deviceId(),
        service.deviceId(),
        service.deviceId(),
      ]);

      expect(ids.toSet(), {server.devices.single.id});
      expect(asked(), [register]);
    });

    test('works with an API key that has the permission', () async {
      server.useKey(service);

      expect(await service.deviceId(), server.devices.single.id);
      expect(asked(), [register]);
    });

    test('is not tried without an install id', () async {
      // Not a string: it can't be read.
      SharedPreferences.setMockInitialValues({installIdPref: 5});

      expect(await service.deviceId(), isNull);
      expect(server.requests, isEmpty);
    });

    test('is not tried on a platform with no name', () async {
      service = FakeRommServer.service(platform: null);
      server.signIn(service);

      expect(await service.deviceId(), isNull);
      expect(server.requests, isEmpty);
    });

    test('with an expired token refreshes it first', () async {
      service.configure(
        serverUrl: 'http://romm.test',
        username: 'player',
        password: 'secret',
        accessToken: 'expired',
        refreshToken: server.issue(allScopes),
      );

      expect(await service.deviceId(), isNotNull);
      expect(server.lines, [usersMe, signIn, usersMe, register]);
    });
  });

  test('a token that ran out and lacks the permission is signed in '
      'again', () async {
    server.signIn(service, scopes: beforeUpdate);
    await service.verifyStoredConnection();
    server
      ..tokens.remove(service.accessToken)
      ..requests.clear();

    expect(await service.deviceId(), server.devices.single.id);
    expect(server.scopesAsked, [allScopes]);
  });

  group('no device on this connection, and not asked again:', () {
    Future<void> expectNone() async {
      expect(await service.deviceId(), isNull);
      final asked = server.requests.length;
      expect(await service.deviceId(), isNull);
      expect(server.requests, hasLength(asked));
    }

    test('an account RomM says hasn\'t the permission: it isn\'t even '
        'tried', () async {
      server.allowed.remove('devices.write');
      server.signIn(service, scopes: beforeUpdate);

      await expectNone();

      expect(server.lines, [usersMe]);
    });

    test('an account without the permission, when RomM doesn\'t '
        'say', () async {
      server
        ..listsPermissions = false
        ..allowed.remove('devices.write')
        ..signIn(service, scopes: beforeUpdate);

      await expectNone();

      expect(server.sent(register), hasLength(2));
      expect(server.scopesAsked, hasLength(2), reason: 'one sign-in');
    });

    test('an API key without the permission', () async {
      server.useKey(service, scopes: beforeUpdate);

      await expectNone();

      expect(asked(), [register]);
    });

    test('a RomM from before devices', () async {
      server.hasDevices = false;

      await expectNone();

      expect(asked(), [register]);
    });

    test('an API key the server no longer takes', () async {
      service.configure(serverUrl: 'http://romm.test', apiKey: 'gone');

      await expectNone();

      expect(server.lines, [usersMe]);
    });

    test('an answer that RomM can\'t take what was sent', () async {
      server.force(register, FakeRommServer.error(422, 'Unprocessable'));

      await expectNone();
    });

    test('a password the server no longer takes', () async {
      server.password = 'changed';
      server.signIn(service, scopes: beforeUpdate);

      await expectNone();

      expect(asked(), [register, signIn]);
    });

    test('but asked again on the next one', () async {
      server.hasDevices = false;
      await expectNone();
      server.hasDevices = true;

      server.signIn(service);

      expect(await service.deviceId(), isNotNull);
    });
  });

  group('no device this time, and asked again the next:', () {
    for (final (what, answer) in [
      ('a server error', FakeRommServer.error(500, 'Server error')),
      ('a page that isn\'t RomM\'s', http.Response('<html>Hi</html>', 200)),
      ('a proxy\'s 404', http.Response('<html>Not found</html>', 404)),
      ('an answer with no id', http.Response('{"name": "Device"}', 201)),
      ('a list', http.Response('[]', 200)),
      ('an id that is a number', http.Response('{"device_id": 5}', 200)),
      ('an empty id', http.Response('{"device_id": ""}', 200)),
      ('an id with a space', http.Response('{"device_id": "a b"}', 200)),
      (
        'an id past any sense',
        http.Response('{"device_id": "${'a' * 101}"}', 200),
      ),
    ]) {
      test(what, () async {
        server.force(register, answer);

        expect(await service.deviceId(), isNull);
        expect(await service.deviceId(), server.devices.single.id);
      });
    }

    test('no account in the answer', () async {
      server.force(usersMe, http.Response('{"username": "player"}', 200));

      expect(await service.deviceId(), isNull);
      expect(await service.deviceId(), server.devices.single.id);
    });

    test('a server error while signing in again', () async {
      server
        ..signIn(service, scopes: beforeUpdate)
        ..force(signIn, FakeRommServer.error(500, 'Server error'));

      expect(await service.deviceId(), isNull);
      expect(await service.deviceId(), server.devices.single.id);
    });
  });

  group('RomM not reached is told apart from no device:', () {
    for (final (what, error, kind) in [
      (
        'refused',
        const SocketException('Connection refused'),
        RommFailure.unreachable,
      ),
      ('no TLS', const HandshakeException('x'), RommFailure.tls),
      ('too slow', TimeoutException('x'), RommFailure.timeout),
    ]) {
      test('$what when registering', () async {
        server.force(register, error);

        await expectLater(service.deviceId(), failsAs(kind));
        expect(await service.deviceId(), server.devices.single.id);
      });

      test('$what when signing in again', () async {
        server
          ..signIn(service, scopes: beforeUpdate)
          ..force(signIn, error);

        await expectLater(service.deviceId(), failsAs(kind));
        expect(await service.deviceId(), server.devices.single.id);
      });
    }

    for (final status in [408, 429, 502, 503, 504, 520, 524, 530]) {
      for (final line in [usersMe, register, signIn]) {
        test('$status for $line', () async {
          server
            ..signIn(service, scopes: beforeUpdate)
            ..force(line, http.Response('<html>Busy</html>', status));

          await expectLater(
            service.deviceId(),
            throwsA(
              isA<RommException>().having(
                (e) => e.statusCode,
                'status',
                status,
              ),
            ),
          );
          expect(await service.deviceId(), server.devices.single.id);
        });
      }
    }

    test('an answer that never comes', () async {
      service = FakeRommServer.service(
        requests: const Duration(milliseconds: 50),
      );
      server
        ..signIn(service)
        ..beforeAnswer = (_) => Completer<void>().future;

      await expectLater(service.deviceId(), failsAs(RommFailure.timeout));
    });

    test('for everyone asking at once', () async {
      server.force(register, const SocketException('Connection refused'));

      final both = [service.deviceId(), service.deviceId()];

      await Future.wait([
        for (final ask in both)
          expectLater(ask, failsAs(RommFailure.unreachable)),
      ]);
      expect(asked(), [register]);
    });
  });

  group('a token from before the update', () {
    setUp(() => server.signIn(service, scopes: beforeUpdate));

    test('is refused once, and the sign-in after it gets the '
        'permission', () async {
      expect(await service.deviceId(), server.devices.single.id);
      expect(asked(), [register, signIn, register]);
      expect(server.scopesAsked, [allScopes]);
      expect(server.tokens[service.accessToken], contains('devices.write'));
    });

    test('leaves the account as it was', () async {
      await service.verifyStoredConnection();
      final account = service.account;
      final connection = service.session;
      final signIns = service.signIns;
      // What a sync under way would read, at every request it makes.
      final seen = <Object?>{};
      server.beforeAnswer = (_) async => seen.add(service.account);

      await service.deviceId();

      expect(service.account?.scope, account!.scope);
      expect(seen, {account});
      expect(service.session, connection);
      expect(service.signIns, signIns + 1, reason: 'its tokens are new');
    });

    test('forgets the account when the server names another', () async {
      await service.verifyStoredConnection();
      server.account = {
        'id': 1,
        'username': 'player',
        'created_at': '2026-06-01T09:30:00+00:00',
      };

      await expectLater(service.deviceId(), throwsA(isA<RommException>()));

      expect(service.account, isNull);
      expect(service.signIns, 1);
      expect(server.devices, isEmpty, reason: 'not as the old account\'s');
      expect(await service.deviceId(), isNotNull);
      expect(service.account, isNotNull);
    });

    test('forgets the account when the server doesn\'t say', () async {
      await service.verifyStoredConnection();
      server.force(usersMe, FakeRommServer.error(500, 'Server error'));

      expect(await service.deviceId(), isNotNull);

      expect(service.account, isNull);
      expect(service.signIns, 1);
    });

    test('keeps a sign-in another request makes meanwhile', () async {
      await service.verifyStoredConnection();
      // Another request signs in while the account is asked about.
      server.beforeAnswer = (r) async {
        if (r.line != usersMe) return;
        server.beforeAnswer = null;
        await service.authenticate();
      };

      await service.deviceId();

      expect(service.account, isNull, reason: 'asked again');
      expect(service.signIns, 2);
    });
  });

  group('a new connection while registering', () {
    test('gets nothing of the old one\'s answer', () async {
      late String oldId;
      server.afterAnswer = (r) async {
        if (r.line != register) return;
        server.afterAnswer = null;
        oldId = server.devices.single.id;
        // Another account: the same device is another id there.
        server.deleteDevice(oldId);
        server.signIn(service);
      };

      await expectLater(service.deviceId(), connectionChanged);
      final id = await service.deviceId();

      expect(id, isNot(oldId));
      expect(id, server.devices.single.id);
    });

    test('before anything was sent is asked nothing by the old one', () async {
      final old = expectLater(service.deviceId(), connectionChanged);
      server.signIn(service);

      await old;

      expect(server.requests, isEmpty);
    });

    test('is not refused because the old one was', () async {
      server.hasDevices = false;
      server.afterAnswer = (r) async {
        if (r.line != register) return;
        server.afterAnswer = null;
        server.hasDevices = true;
        server.signIn(service);
      };

      await expectLater(service.deviceId(), connectionChanged);
      expect(await service.deviceId(), isNotNull);
    });

    test('registers on its own beside the old one', () async {
      final gate = Completer<void>();
      server.beforeAnswer = (r) =>
          r.line == register ? gate.future : Future.value();
      final old = expectLater(service.deviceId(), connectionChanged);
      await pumpEventQueue();
      server.signIn(service);
      final now = service.deviceId();
      await pumpEventQueue();
      expect(asked(), [register, register]);

      gate.complete();

      await old;
      expect(await now, server.devices.single.id);
      expect(await service.deviceId(), server.devices.single.id);
      expect(server.sent(register), hasLength(2));
    });

    for (final line in [signIn, usersMe]) {
      test('during its $line sends nothing more', () async {
        server.signIn(service, scopes: beforeUpdate);
        await service.verifyStoredConnection();
        server.requests.clear();
        server.afterAnswer = (r) async {
          if (r.line != line) return;
          server.afterAnswer = null;
          server.signIn(service);
        };

        await expectLater(service.deviceId(), connectionChanged);

        expect(server.lines.last, line);
        expect(service.signIns, 0);
      });
    }
  });

  test(
    'the log says it registered or was refused, and names nothing',
    () async {
      LoggerService.instance.startCapture();
      final id = await service.deviceId();
      server.useKey(service, scopes: beforeUpdate);
      await service.deviceId();
      server
        ..signIn(service)
        ..force(register, FakeRommServer.error(500, 'Server error'));
      await service.deviceId();
      final log = LoggerService.instance.takeCapture().join('\n');

      expect(log, contains('registered this device'));
      expect(log, contains('not registered (403)'));
      expect(log, contains('not registered (500)'));
      for (final secret in [id!, installA, 'Device A', 'neostation-']) {
        expect(log, isNot(contains(secret)));
      }
    },
  );

  group('play sessions', () {
    test('carry the device beside them', () async {
      await service.ingestPlaySessions([session(10), session(11)]);

      final body = server.sent(push).single.json;
      expect(body.keys, unorderedEquals(['device_id', 'sessions']));
      expect(body['device_id'], server.devices.single.id);
      expect(body['sessions'], [
        session(10).toIngestJson(),
        session(11).toIngestJson(),
      ]);
      expect(server.sessions.map((s) => s['device_id']).toSet(), {
        server.devices.single.id,
      });
    });

    test('register once for several batches', () async {
      await service.ingestPlaySessions([session(10)]);
      await service.ingestPlaySessions([session(11)]);

      expect(asked(), [register, push, push]);
    });

    test('sent again are known as the same', () async {
      await service.ingestPlaySessions([session()]);
      await service.ingestPlaySessions([session()]);

      expect(server.sessions, hasLength(1));
    });

    test('of none ask nothing', () async {
      await service.ingestPlaySessions(const []);

      expect(server.requests, isEmpty);
    });

    for (final (what, prepare) in [
      (
        'is refused',
        () => server.useKey(service, scopes: '$baseScopes $playtimeScopes'),
      ),
      ('is too old', () => server.hasDevices = false),
      (
        'fails',
        () => server.force(register, FakeRommServer.error(500, 'Server error')),
      ),
    ]) {
      test('go without a device when registering $what', () async {
        prepare();

        final result = await service.ingestPlaySessions([session()]);

        expect(result.acceptedIndexes, {0});
        expect(server.sent(push).single.json.keys, ['sessions']);
        expect(service.playtimeSyncAvailable, isTrue);
        expect(service.playtimePullAvailable, isTrue);
      });
    }

    for (final (what, answer) in <(String, Object)>[
      ('be reached', const SocketException('Connection refused')),
      ('answer', http.Response('<html>Bad gateway</html>', 502)),
    ]) {
      test('are not sent when RomM can\'t $what to register', () async {
        server.force(register, answer);

        await expectLater(
          service.ingestPlaySessions([session()]),
          throwsA(isA<RommException>()),
        );

        expect(server.sent(push), isEmpty);
        expect(service.playtimeSyncAvailable, isTrue);
      });
    }

    test('of a key bound to a device name that one, and nothing is '
        'registered', () async {
      final bound = server.addDevice(client: 'Other app', hostname: 'handheld');
      for (final known in [false, true]) {
        server.useKey(service);
        server.boundTo[service.apiKey] = bound.id;
        if (known) await service.verifyStoredConnection();

        await service.ingestPlaySessions([session(known ? 11 : 10)]);
      }

      expect(server.sessions.map((s) => s['device_id']), [bound.id, bound.id]);
      expect(asked(), [push, push]);
      expect(server.devices, hasLength(1));
      // Another sign-in on the same account has nothing to do with it.
      server.signIn(service);
      expect(await service.deviceId(), isNot(bound.id));
    });

    test('of a password sign-in name this install\'s device, whatever "who am '
        'I" gives', () async {
      final other = server.addDevice(client: 'Other app', hostname: 'handheld');
      server.force(
        usersMe,
        http.Response(
          jsonEncode({...server.account, 'current_device_id': other.id}),
          200,
        ),
      );

      expect(await service.deviceId(), server.devices.last.id);
      expect(server.devices, hasLength(2));
    });

    test('name no odd id "who am I" gives as the key\'s device', () async {
      server.useKey(service);
      server.boundTo[service.apiKey] = 'a b';

      expect(await service.deviceId(), server.devices.single.id);
    });

    test('of a key bound to a device RomM doesn\'t name go up under that '
        'one', () async {
      final bound = server.addDevice(client: 'Other app', hostname: 'handheld');
      server
        ..namesKeysDevice = false
        ..useKey(service);
      server.boundTo[service.apiKey] = bound.id;

      await service.ingestPlaySessions([session(10)]);
      await service.ingestPlaySessions([session(11)]);

      expect(server.sessions.map((s) => s['device_id']), [bound.id, bound.id]);
      expect(asked(), [register, push, push, push], reason: 'refused once');
      expect(server.devices, hasLength(2), reason: 'RomM adds one each time');
      expect(service.playtimeSyncAvailable, isTrue);
    });

    for (final detail in ['Not Found', 'Game with ID 7 not found']) {
      test('answered "$detail" whatever the device still end playtime '
          'sync', () async {
        for (var i = 0; i < 2; i++) {
          server.force(push, FakeRommServer.error(404, detail));
        }

        await expectLater(
          service.ingestPlaySessions([session()]),
          throwsA(isA<RommException>()),
        );

        expect(service.playtimeSyncAvailable, isFalse);
        expect(await service.deviceId(), isNotNull, reason: 'not to blame');
      });
    }

    test('of a connection since replaced reach neither', () async {
      server.afterAnswer = (r) async {
        if (r.line != register) return;
        server.afterAnswer = null;
        server.signIn(service);
      };

      await expectLater(
        service.ingestPlaySessions([session()]),
        connectionChanged,
      );

      expect(server.sent(push), isEmpty);
    });

    test('of a connection replaced before they are sent reach '
        'neither', () async {
      await service.deviceId();
      server.requests.clear();
      final sending = expectLater(
        service.ingestPlaySessions([session()]),
        connectionChanged,
      );
      server.signIn(service);

      await sending;

      expect(server.requests, isEmpty);
    });

    test('of a connection replaced while the install id is read reach '
        'neither', () async {
      SharedPreferences.setMockInitialValues({installIdPref: 5});
      final sending = expectLater(
        service.ingestPlaySessions([session()]),
        connectionChanged,
      );
      server.signIn(service);

      await sending;

      expect(server.requests, isEmpty);
    });
  });

  group('the queue', () {
    final dbHelper = DatabaseTestHelper();
    late DatabaseAdapter db;

    setUp(() async {
      db = await dbHelper.setUp();
      for (final sql in [
        SqliteMigrations.createAppRommRomMapTableSql,
        SqliteMigrations.createAppRommPlaySessionsTableSql,
        SqliteMigrations.createAppRommPlaytimeStateTableSql,
        SqliteMigrations.createAppRommLinkScopeTableSql,
        SqliteMigrations.createAppRommParkedRowsTableSql,
      ]) {
        await db.execute(sql);
      }
      CredentialStore.debugUseBackends(
        secure: MemoryBackend(),
        file: MemoryBackend(),
      );
      RommPlaytimeService.releaseGoneRoms();
    });

    tearDown(() async {
      RommPlaytimeService.releaseGoneRoms();
      CredentialStore.debugReset();
      await dbHelper.tearDown();
    });

    Future<void> queue() => db.execute(
      'INSERT INTO app_romm_play_sessions '
      '(romm_rom_id, rom_path, start_time, end_time, duration_ms) '
      'VALUES (7, ?, ?, ?, 60000)',
      ['/roms/x.sfc', '2026-12-01T10:00:00Z', '2026-12-01T10:01:00Z'],
    );

    Future<int> queued() async =>
        (await db.query('app_romm_play_sessions')).length;

    test('with nothing in it registers nothing', () async {
      expect(await RommPlaytimeService.flushQueuedSessions(service), 0);

      expect(server.requests, isEmpty);
    });

    test('goes up under the device', () async {
      await queue();

      expect(await RommPlaytimeService.flushQueuedSessions(service), 1);

      expect(server.sessions.single['device_id'], server.devices.single.id);
      expect(await queued(), 0);
    });

    test('keeps its sessions while RomM can\'t be reached to '
        'register', () async {
      await queue();
      server.force(register, const SocketException('Connection refused'));

      expect(await RommPlaytimeService.flushQueuedSessions(service), 0);
      expect(await queued(), 1);

      expect(await RommPlaytimeService.flushQueuedSessions(service), 1);
      expect(server.sessions.single['device_id'], server.devices.single.id);
      expect(await queued(), 0);
    });

    test('goes up without a device when RomM refuses one', () async {
      await queue();
      server.useKey(service, scopes: '$baseScopes $playtimeScopes');

      expect(await RommPlaytimeService.flushQueuedSessions(service), 1);

      expect(server.sessions.single['device_id'], isNull);
      expect(await queued(), 0);
    });

    test('registering with an old token keeps the connection checked, and '
        'its new tokens', () async {
      final provider = RommProvider();
      addTearDown(provider.dispose);
      await RommRepository.saveConfig(
        serverUrl: 'http://romm.test',
        username: 'player',
        password: 'secret',
      );
      await RommRepository.saveTokens(
        accessToken: server.issue(beforeUpdate),
        refreshToken: server.issue(beforeUpdate),
        tokenExpires: null,
      );
      await provider.initialize();
      expect(await provider.ensureAccountChecked(), isTrue);
      final epoch = provider.idEpoch;

      expect(await provider.service.deviceId(), isNotNull);
      server.requests.clear();

      expect(await provider.ensureAccountChecked(), isTrue);
      expect(server.requests, isEmpty, reason: 'nothing to ask');
      expect(provider.idEpoch, epoch);
      expect(provider.accountSwitches, 0);
      final saved = await RommRepository.getConfig();
      expect(
        server.tokens[saved!['access_token']],
        contains('devices.write'),
        reason: 'or every start would be refused once',
      );
    });
  });
}
