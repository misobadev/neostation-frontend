import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/data/datasources/sqlite_migrations.dart';
import 'package:neostation/data/datasources/sqlite_service.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/models/romm_platform.dart';
import 'package:neostation/models/romm_rom.dart';
import 'package:neostation/models/system_model.dart';
import 'package:neostation/providers/romm_provider.dart';
import 'package:neostation/repositories/romm_link_scope_repository.dart';
import 'package:neostation/repositories/romm_repository.dart';
import 'package:neostation/repositories/romm_save_map_repository.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/romm_playtime_service.dart';
import 'package:neostation/services/romm_service.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

import 'database_test_helper.dart';
import 'fake_credential_backends.dart';

// NEO-311: RomM game ids belong to one server, and the game links, queued play
// sessions and playtime ledger all hold them. Signing in as another account
// (another server, or this one rebuilt) sets them aside before anything syncs,
// and a restored connection syncs nothing until the server has said which
// account it is.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final dbHelper = DatabaseTestHelper();
  late DatabaseAdapter db;
  late RommProvider provider;
  late List<String> requests;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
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
    provider = RommProvider();
    requests = [];
  });

  tearDown(() async {
    provider.dispose();
    RommService.debugUseHttpClient(null);
    CredentialStore.debugReset();
    await dbHelper.tearDown();
  });

  const serverA = {'id': 1, 'created_at': '2025-03-01T10:00:00+00:00'};
  // The same server rebuilt: its first admin is id 1 again, created anew.
  const rebuilt = {'id': 1, 'created_at': '2026-12-01T09:00:00+00:00'};

  /// A RomM that names [account] and, until [usersMe] completes, holds the
  /// `/api/users/me` answer.
  void serve(Map<String, Object> account, {Completer<void>? usersMe}) {
    RommService.debugUseHttpClient(
      MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path == '/api/users/me') {
          await usersMe?.future;
          return http.Response(
            jsonEncode({'username': 'player', ...account}),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );
  }

  Future<void> link(String romname, int id) => db.execute(
    'INSERT INTO app_romm_rom_map '
    '(romname, system_folder, romm_rom_id, romm_fs_name, link_source) '
    'VALUES (?, ?, ?, ?, ?)',
    [romname, 'snes', id, romname, 'download'],
  );

  Future<List<String>> links() async => [
    for (final row in await db.query('app_romm_rom_map', orderBy: 'romname'))
      '${row['romname']}=${row['romm_rom_id']}',
  ];

  Future<RommException?> connectWithKey() =>
      provider.connect(serverUrl: 'https://romm.local', apiKey: 'test-key');

  Future<void> settle(bool Function() done) async {
    for (var i = 0; i < 200 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  test('the first account to connect keeps the links already there', () async {
    await link('Chrono Trigger.sfc', 7);
    serve(serverA);

    expect(await connectWithKey(), isNull);

    expect(await links(), ['Chrono Trigger.sfc=7']);
    expect(
      await RommLinkScopeRepository.currentScope(),
      'romm-account:1@1740823200',
    );
    expect(await provider.ensureAccountChecked(), isTrue);
  });

  test('connecting to a rebuilt server sets the old links aside', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    await provider.disconnect();

    serve(rebuilt);
    expect(await connectWithKey(), isNull);

    expect(await links(), isEmpty);
    expect(await db.query('app_romm_parked_rows'), hasLength(1));
  });

  test('connecting back to the first account brings its links back', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    await provider.disconnect();
    serve(rebuilt);
    await connectWithKey();
    await provider.disconnect();

    serve(serverA);
    await connectWithKey();

    expect(await links(), ['Chrono Trigger.sfc=7']);
  });

  test('a restored connection syncs nothing until the account is checked, '
      'then finds the server rebuilt', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    provider.dispose();
    provider = RommProvider();

    final usersMe = Completer<void>();
    serve(rebuilt, usersMe: usersMe);
    await provider.initialize();
    // Shown connected at once, for the cached library.
    expect(provider.status, RommConnectionStatus.connected);
    var checked = false;
    unawaited(provider.ensureAccountChecked().then((v) => checked = v));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(checked, isFalse, reason: 'waits for the server to answer');
    expect(await links(), ['Chrono Trigger.sfc=7']);

    usersMe.complete();
    await settle(() => checked);

    expect(checked, isTrue);
    expect(await links(), isEmpty);
  });

  test(
    'nothing is pushed for playtime before the account is checked',
    () async {
      serve(serverA);
      await connectWithKey();
      // Let the connect's own playtime push (of an empty queue) finish.
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await db.execute(
        'INSERT INTO app_romm_play_sessions '
        '(romm_rom_id, rom_path, start_time, end_time, duration_ms) '
        'VALUES (7, ?, ?, ?, 60000)',
        ['/roms/x.sfc', '2026-11-30T10:00:00', '2026-11-30T10:01:00'],
      );
      provider.dispose();
      provider = RommProvider();
      requests.clear();

      final usersMe = Completer<void>();
      serve(rebuilt, usersMe: usersMe);
      await provider.initialize();
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(requests, isNot(contains('/api/play-sessions')));
      usersMe.complete();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      // The session was account A's: set aside, not sent to the rebuilt server.
      expect(requests, isNot(contains('/api/play-sessions')));
      expect(await db.query('app_romm_play_sessions'), isEmpty);
    },
  );

  test('a restored connection that started offline is checked once the server '
      'answers', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    provider.dispose();
    provider = RommProvider();

    var online = false;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        requests.add(request.url.path);
        if (!online) throw const SocketException('Network is unreachable');
        if (request.url.path == '/api/users/me') {
          return http.Response(jsonEncode({'username': 'p', ...serverA}), 200);
        }
        return http.Response('[]', 200);
      }),
    );
    await provider.initialize();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(await provider.ensureAccountChecked(), isFalse);

    online = true;
    expect(await provider.ensureAccountChecked(), isTrue);
    expect(await links(), ['Chrono Trigger.sfc=7']);
  });

  test('an answer that names no account keeps the links and syncs', () async {
    await link('Chrono Trigger.sfc', 7);
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (request.url.path == '/api/users/me') {
          return http.Response(jsonEncode({'username': 'player'}), 200);
        }
        return http.Response('[]', 200);
      }),
    );

    expect(await connectWithKey(), isNull);

    expect(await provider.ensureAccountChecked(), isTrue);
    expect(await links(), ['Chrono Trigger.sfc=7']);
    expect(await RommLinkScopeRepository.currentScope(), isNull);
  });

  test('after a disconnect nothing is left waiting for a check', () async {
    final usersMe = Completer<void>();
    serve(serverA, usersMe: usersMe);
    await RommRepository.saveConfig(
      serverUrl: 'https://romm.local',
      apiKey: 'test-key',
    );
    await provider.initialize();

    await provider.disconnect();
    usersMe.complete();

    // Not connected: each sync path already stops there.
    expect(provider.isConnected, isFalse);
    expect(await provider.ensureAccountChecked(), isTrue);
  });

  test('a link written before the account is checked waits for the check, '
      'so it is not set aside with the old account\'s', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    provider.dispose();
    provider = RommProvider();

    final usersMe = Completer<void>();
    serve(rebuilt, usersMe: usersMe);
    await provider.initialize();
    const rom = RommRom(
      id: 3,
      name: 'Zelda',
      platformId: 1,
      platformSlug: 'snes',
      fsName: 'Zelda.sfc',
      fsNameNoExt: 'Zelda',
      fsExtension: 'sfc',
    );
    const copy = RommLocalCopy(
      system: SystemModel(
        id: 'snes',
        folderName: 'snes',
        realName: 'Super Nintendo',
        iconImage: '',
        color: '#000000',
      ),
      directory: '/roms/snes',
      filename: 'Zelda.sfc',
    );
    final write = provider.linkLocalCopy(rom, copy);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(await links(), ['Chrono Trigger.sfc=7'], reason: 'not yet written');

    usersMe.complete();
    expect(await write, RommMappingWriteResult.written);

    expect(await links(), ['Zelda.sfc=3']);
  });

  test('a link written before a later connection\'s first check is written '
      'once it is checked', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    final usersMe = Completer<void>();
    serve(rebuilt, usersMe: usersMe);

    // The same provider, restoring the saved connection: its first check
    // finds the server rebuilt, which says nothing of what was read since.
    await provider.initialize();
    final write = provider.putManualLinkFrom(
      provider.idEpoch,
      romname: 'Zelda.sfc',
      systemFolder: 'snes',
      rommRomId: 3,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    usersMe.complete();

    expect(await write, isTrue);
    expect(await links(), ['Zelda.sfc=3']);
  });

  test('a password sign-in reads the account too', () async {
    await link('Chrono Trigger.sfc', 7);
    RommService.debugUseHttpClient(
      MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path == '/api/token') {
          return http.Response(
            jsonEncode({
              'access_token': 'test-token',
              'refresh_token': 'test-refresh',
              'expires_in': 3600,
            }),
            200,
          );
        }
        if (request.url.path == '/api/users/me') {
          return http.Response(
            jsonEncode({'username': 'player', ...serverA}),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );

    expect(
      await provider.connect(
        serverUrl: 'https://romm.local',
        username: 'player',
        password: 'secret',
      ),
      isNull,
    );

    expect(
      await RommLinkScopeRepository.currentScope(),
      'romm-account:1@1740823200',
    );
  });

  test('a new connection forgets the last one\'s account', () async {
    serve(serverA);
    await connectWithKey();
    expect(provider.service.account, isNotNull);

    provider.service.configure(serverUrl: 'https://other.local', apiKey: 'k');

    expect(provider.service.account, isNull);
  });

  Future<void> waitFor(Future<bool> Function() done) async {
    for (var i = 0; i < 200 && !await done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// A connection to [serverA] saved and restored by a fresh provider, which
  /// [initialize]s it against whatever client is set.
  Future<void> restoreSaved() async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    provider.dispose();
    provider = RommProvider();
    requests.clear();
  }

  test('startup asks the server which account this is once', () async {
    await restoreSaved();
    final usersMe = Completer<void>();
    serve(serverA, usersMe: usersMe);

    await provider.initialize();
    final checked = provider.ensureAccountChecked();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    usersMe.complete();

    expect(await checked, isTrue);
    expect(requests.where((path) => path == '/api/users/me'), hasLength(1));
  });

  test('a saved account the server rejects when it is checked late is shown '
      'as rejected', () async {
    await restoreSaved();
    var reachable = false;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (!reachable) throw const SocketException('Network is unreachable');
        return http.Response('{"detail": "Invalid"}', 401);
      }),
    );
    await provider.initialize();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(await provider.ensureAccountChecked(), isFalse);
    expect(provider.accountCheckUnreachable, isTrue);
    expect(provider.status, RommConnectionStatus.connected);

    reachable = true;
    expect(await provider.ensureAccountChecked(), isFalse);

    expect(provider.status, RommConnectionStatus.error);
    expect(provider.restoreFailure, isNotNull);
    expect(provider.accountCheckUnreachable, isFalse);
  });

  test('tokens refreshed by a late account check are kept', () async {
    await RommRepository.saveConfig(
      serverUrl: 'https://romm.local',
      username: 'player',
      password: 'secret',
    );
    // Expired: the next request refreshes it first.
    await RommRepository.saveTokens(
      accessToken: 'expired',
      refreshToken: 'refresh',
      tokenExpires: 1,
    );
    var reachable = false;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (!reachable) throw const SocketException('Network is unreachable');
        if (request.url.path == '/api/token') {
          return http.Response(
            jsonEncode({'access_token': 'fresh', 'expires': 3600}),
            200,
          );
        }
        if (request.url.path == '/api/users/me') {
          return http.Response(
            jsonEncode({'username': 'player', ...serverA}),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    await provider.initialize();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    reachable = true;
    expect(await provider.ensureAccountChecked(), isTrue);

    expect((await RommRepository.getConfig())!['access_token'], 'fresh');
  });

  test('a password sign-in that is not answered like RomM fails, as an API '
      'key\'s does', () async {
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (request.url.path == '/api/token') {
          return http.Response(jsonEncode({'access_token': 't'}), 200);
        }
        return http.Response('<html>Sign in to the network</html>', 200);
      }),
    );

    final error = await provider.connect(
      serverUrl: 'https://romm.local',
      username: 'player',
      password: 'secret',
    );

    expect(error?.kind, RommFailure.notRomm);
    expect(provider.isConnected, isFalse);
  });

  test('an answer for a connection since replaced names no account', () async {
    final usersMe = Completer<void>();
    serve(serverA, usersMe: usersMe);
    final service = RommService()
      ..configure(
        serverUrl: 'https://romm.local',
        username: 'p',
        password: 's',
        accessToken: 'a',
      );
    final verifying = service.verifyStoredConnection();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    service.configure(
      serverUrl: 'https://other.local',
      username: 'p',
      password: 's',
      accessToken: 'a',
    );
    usersMe.complete();
    await verifying.catchError((Object _) {});

    expect(service.account, isNull);
  });

  test('a server rebuilt while connected is checked again once the app has '
      'signed in to it again', () async {
    await link('Chrono Trigger.sfc', 7);
    var rebuiltNow = false;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path == '/api/token') {
          final grant = Uri.splitQueryString(request.body)['grant_type'];
          // The rebuilt server knows nothing of the old refresh token.
          if (rebuiltNow && grant == 'refresh_token') {
            return http.Response('', 401);
          }
          return http.Response(
            jsonEncode({
              'access_token': rebuiltNow ? 'token-b' : 'token-a',
              'refresh_token': 'refresh',
              'expires': 3600,
            }),
            200,
          );
        }
        if (rebuiltNow &&
            request.headers['Authorization'] == 'Bearer token-a') {
          return http.Response('', 401);
        }
        if (request.url.path == '/api/users/me') {
          return http.Response(
            jsonEncode({
              'username': 'player',
              ...rebuiltNow ? rebuilt : serverA,
            }),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    expect(
      await provider.connect(
        serverUrl: 'https://romm.local',
        username: 'player',
        password: 'secret',
      ),
      isNull,
    );
    expect(await links(), ['Chrono Trigger.sfc=7']);

    rebuiltNow = true;
    // Its token refused, and the refresh too: the app signs in again.
    await provider.service.getPlatforms();

    expect(await provider.ensureAccountChecked(), isTrue);
    expect(await links(), isEmpty);
    expect(
      await RommLinkScopeRepository.currentScope(),
      RommAccount.fromJson(rebuilt)!.scope,
    );
  });

  test('a server rebuilt while connected is noticed when the library '
      'loads', () async {
    serve(serverA);
    await connectWithKey();
    await link('Chrono Trigger.sfc', 7);
    final revision = provider.downloadsRevision;

    serve(rebuilt);
    await provider.loadPlatforms();
    await waitFor(() async => (await links()).isEmpty);

    expect(await links(), isEmpty);
    expect(provider.accountSwitches, 1);
    expect(
      provider.downloadsRevision,
      greaterThan(revision),
      reason: 'what was downloaded is shown again',
    );
    expect(await provider.ensureAccountChecked(), isTrue);
  });

  test('loading the library checks a restored account that could not be '
      'checked at startup', () async {
    await restoreSaved();
    var reachable = false;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (!reachable) throw const SocketException('Network is unreachable');
        if (request.url.path == '/api/users/me') {
          return http.Response(jsonEncode({'username': 'p', ...rebuilt}), 200);
        }
        return http.Response('[]', 200);
      }),
    );
    await provider.initialize();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    reachable = true;
    await provider.loadPlatforms();
    await waitFor(() async => (await links()).isEmpty);

    expect(await links(), isEmpty);
  });

  test('a connect that fails leaves nothing waiting for a check', () async {
    RommService.debugUseHttpClient(
      MockClient((request) async => http.Response('{"detail": "No"}', 401)),
    );

    expect(await connectWithKey(), isNotNull);

    expect(provider.isConnected, isFalse);
    expect(await provider.ensureAccountChecked(), isTrue);
  });

  test('nothing uses the links while a connection is being made', () async {
    final usersMe = Completer<void>();
    serve(serverA, usersMe: usersMe);

    final connecting = connectWithKey();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    expect(await provider.ensureAccountChecked(), isFalse);
    usersMe.complete();
    expect(await connecting, isNull);
    expect(await provider.ensureAccountChecked(), isTrue);
  });

  test('a sign-in to a rebuilt server while connecting sends it no '
      'playtime', () async {
    await RommLinkScopeRepository.adopt(RommAccount.fromJson(serverA)!.scope);
    await link('Chrono Trigger.sfc', 7);
    await db.execute(
      'INSERT INTO app_romm_play_sessions '
      '(romm_rom_id, rom_path, start_time, end_time, duration_ms) '
      'VALUES (7, ?, ?, ?, 60000)',
      ['/roms/x.sfc', '2026-11-30T10:00:00', '2026-11-30T10:01:00'],
    );
    final server = _PasswordServer(requests, account: serverA);
    RommService.debugUseHttpClient(server.client);
    // While the connect saves the password: the server is rebuilt, and the
    // app signs in to it again.
    final store = _HookBackend()
      ..onWrite = () async {
        server.rebuild(rebuilt);
        await provider.service.getPlatforms();
      };
    CredentialStore.debugUseBackends(secure: store, file: store);

    expect(
      await provider.connect(
        serverUrl: 'https://romm.local',
        username: 'player',
        password: 'secret',
      ),
      isNull,
    );
    expect(await provider.ensureAccountChecked(), isTrue);
    await waitFor(
      () async => (await db.query('app_romm_play_sessions')).isEmpty,
    );

    expect(requests, isNot(contains('/api/play-sessions')));
    expect(await db.query('app_romm_play_sessions'), isEmpty);
    expect(await links(), isEmpty);
    expect(
      await RommLinkScopeRepository.currentScope(),
      RommAccount.fromJson(rebuilt)!.scope,
    );
  });

  test('a link for a game read before the server was found rebuilt is not '
      'written', () async {
    final server = _PasswordServer(requests, account: serverA);
    RommService.debugUseHttpClient(server.client);
    expect(
      await provider.connect(
        serverUrl: 'https://romm.local',
        username: 'player',
        password: 'secret',
      ),
      isNull,
    );
    // The game id the user picked, read from the server as it was.
    final epoch = provider.idEpoch;
    server.rebuild(rebuilt);
    // Its token refused, and the refresh too: the app signs in again.
    await provider.service.getPlatforms();
    final usersMe = server.usersMe = Completer<void>();

    final write = provider.putManualLinkFrom(
      epoch,
      romname: 'Zelda.sfc',
      systemFolder: 'snes',
      rommRomId: 3,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    usersMe.complete();

    expect(await write, isFalse);
    expect(await links(), isEmpty);
    expect(provider.accountSwitches, 1);
  });

  test('a link picked under a connection since replaced is not '
      'written', () async {
    serve(serverA);
    await connectWithKey();
    final epoch = provider.idEpoch;
    await provider.disconnect();
    await connectWithKey();

    Future<bool> pick(int epoch) => provider.putManualLinkFrom(
      epoch,
      romname: 'Zelda.sfc',
      systemFolder: 'snes',
      rommRomId: 3,
    );

    expect(await pick(epoch), isFalse);
    expect(await links(), isEmpty);
    expect(await pick(provider.idEpoch), isTrue);
    expect(await links(), ['Zelda.sfc=3']);
  });

  test('an RA progress answer for a connection since replaced names no '
      'account', () async {
    final usersMe = Completer<void>();
    serve(serverA, usersMe: usersMe);
    final service = RommService()
      ..configure(
        serverUrl: 'https://romm.local',
        username: 'p',
        password: 's',
        accessToken: 'a',
      );
    final progression = service.getRaProgression();
    await Future<void>.delayed(const Duration(milliseconds: 10));
    service.configure(
      serverUrl: 'https://other.local',
      username: 'p',
      password: 's',
      accessToken: 'a',
    );
    usersMe.complete();
    await progression.catchError((Object _) => <int, int>{});

    expect(service.account, isNull);
  });

  test('loading more of the library checks a restored account that could not '
      'be checked at startup', () async {
    await restoreSaved();
    var reachable = false;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (!reachable) throw const SocketException('Network is unreachable');
        if (request.url.path == '/api/users/me') {
          return http.Response(jsonEncode({'username': 'p', ...rebuilt}), 200);
        }
        return http.Response('[]', 200);
      }),
    );
    await provider.initialize();
    await Future<void>.delayed(const Duration(milliseconds: 30));

    reachable = true;
    await provider.loadMoreRoms();
    await waitFor(() async => (await links()).isEmpty);

    expect(await links(), isEmpty);
  });

  test('a server rebuilt while connected has its platforms loaded '
      'again', () async {
    var account = serverA;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        requests.add(request.url.path);
        return switch (request.url.path) {
          '/api/users/me' => http.Response(
            jsonEncode({'username': 'p', ...account}),
            200,
          ),
          '/api/platforms' => http.Response(
            jsonEncode([
              {'id': 1, 'name': 'NES', 'slug': 'nes', 'rom_count': 1},
            ]),
            200,
          ),
          _ => http.Response('[]', 200),
        };
      }),
    );
    await connectWithKey();
    await provider.loadPlatforms();
    expect(provider.platforms, hasLength(1), reason: provider.lastError);
    // Let the first load's RA progress (which names the account) land.
    await Future<void>.delayed(const Duration(milliseconds: 30));

    account = rebuilt;
    requests.clear();
    await provider.loadPlatforms(force: true);
    await waitFor(
      () async =>
          requests.where((path) => path == '/api/platforms').length >= 2,
    );

    expect(provider.accountSwitches, 1);
    expect(requests.where((path) => path == '/api/platforms'), hasLength(2));
  });

  Future<void> queuePlay() => db.execute(
    'INSERT INTO app_romm_play_sessions '
    '(romm_rom_id, rom_path, start_time, end_time, duration_ms) '
    'VALUES (7, ?, ?, ?, 60000)',
    ['/roms/x.sfc', '2026-11-30T10:00:00', '2026-11-30T10:01:00'],
  );

  Future<RommException?> connectWithPassword() => provider.connect(
    serverUrl: 'https://romm.local',
    username: 'player',
    password: 'secret',
  );

  test('queued playtime goes up once a new connection has its '
      'account', () async {
    await queuePlay();
    RommService.debugUseHttpClient(
      _PasswordServer(requests, account: serverA).client,
    );

    expect(await connectWithPassword(), isNull);
    await waitFor(() async => requests.contains('/api/play-sessions'));

    expect(requests, contains('/api/play-sessions'));
  });

  test('queued playtime goes up once a restored account is '
      'checked', () async {
    final server = _PasswordServer(requests, account: serverA);
    RommService.debugUseHttpClient(server.client);
    expect(await connectWithPassword(), isNull);
    // Let the connect's own playtime push (of an empty queue) finish.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    provider.dispose();
    provider = RommProvider();
    await queuePlay();
    requests.clear();

    await provider.initialize();
    expect(await provider.ensureAccountChecked(), isTrue);
    await waitFor(() async => requests.contains('/api/play-sessions'));

    expect(requests, contains('/api/play-sessions'));
  });

  test('two pushes at once send the queued playtime once', () async {
    await queuePlay();
    var posts = 0;
    RommService.debugUseHttpClient(
      MockClient((request) async {
        if (request.url.path == '/api/play-sessions') {
          posts++;
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return http.Response(
            jsonEncode({
              'results': [
                {'index': 0, 'status': 'created'},
              ],
              'created_count': 1,
            }),
            200,
          );
        }
        return http.Response('[]', 200);
      }),
    );
    final service = RommService()
      ..configure(serverUrl: 'https://romm.local', apiKey: 'k');

    await Future.wait([
      RommPlaytimeService.flushQueuedSessions(service),
      RommPlaytimeService.flushQueuedSessions(service),
    ]);

    expect(posts, 1);
    expect(await db.query('app_romm_play_sessions'), isEmpty);
  });

  group('on disk', () {
    late Directory romRoot;
    const rom = RommRom(
      id: 42,
      name: 'Super Game',
      platformId: 7,
      platformSlug: 'nes',
      fsName: 'Super Game.bin',
      fsNameNoExt: 'Super Game',
      fsExtension: 'bin',
    );

    setUp(() async {
      romRoot = await Directory.systemTemp.createTemp('neostation_romm_scope_');
      await db.execute(
        "INSERT INTO app_system_extensions (system_id, extension) "
        "VALUES ('sys-nes', 'bin')",
      );
      provider.dispose();
      provider = _NesProvider();
    });

    tearDown(() async {
      if (await romRoot.exists()) await romRoot.delete(recursive: true);
    });

    Future<void> downloadRow(String romname) => db.execute(
      'INSERT INTO app_romm_rom_map '
      '(romname, system_folder, romm_rom_id, romm_fs_name, link_source) '
      'VALUES (?, ?, ?, ?, ?)',
      [romname, 'nes', 42, romname, 'download'],
    );

    /// A connection to [serverA] saved, for a fresh provider to restore.
    Future<void> restoreSavedNes() async {
      serve(serverA);
      await connectWithKey();
      provider.dispose();
      provider = _NesProvider();
      requests.clear();
    }

    /// A RomM that can't say which account this is (its `/api/users/me`
    /// fails) but serves everything else.
    void serveBroken() => RommService.debugUseHttpClient(
      MockClient((request) async {
        requests.add(request.url.path);
        if (request.url.path == '/api/users/me') {
          return http.Response('boom', 500);
        }
        return http.Response.bytes([1, 2, 3], 200);
      }),
    );

    test('a recorded name is not used to find a game while the account is '
        'unchecked', () async {
      serve(serverA);
      await connectWithKey();
      // Found only by the name its link records.
      await downloadRow('Super Game (Europe).bin');
      final file = File(p.join(romRoot.path, 'nes', 'Super Game (Europe).bin'));
      await file.create(recursive: true);
      provider.dispose();
      provider = _NesProvider();
      final usersMe = Completer<void>();
      serve(serverA, usersMe: usersMe);
      await provider.initialize();

      expect(await provider.findLocalCopy(rom, [romRoot.path]), isNull);
      expect(await provider.isDownloadedCached(rom, [romRoot.path]), isFalse);

      usersMe.complete();
      expect(await provider.ensureAccountChecked(), isTrue);
      expect(
        (await provider.findLocalCopy(rom, [romRoot.path]))?.filename,
        'Super Game (Europe).bin',
      );
      expect(
        await provider.isDownloadedCached(rom, [romRoot.path]),
        isTrue,
        reason: 'what was missed while unchecked is looked for again',
      );
    });

    test('after a password sign-in a game is found by the name its link '
        'records', () async {
      await downloadRow('Super Game (Europe).bin');
      await File(p.join(romRoot.path, 'nes', 'Super Game (Europe).bin'))
          .create(recursive: true);
      RommService.debugUseHttpClient(
        _PasswordServer(requests, account: serverA).client,
      );

      expect(
        await provider.connect(
          serverUrl: 'https://romm.local',
          username: 'player',
          password: 'secret',
        ),
        isNull,
      );

      expect(
        (await provider.findLocalCopy(rom, [romRoot.path]))?.filename,
        'Super Game (Europe).bin',
      );
    });

    test('a press waits for the account check before looking for a copy on '
        'disk', () async {
      serve(serverA);
      await connectWithKey();
      await downloadRow('Super Game (Europe).bin');
      await File(p.join(romRoot.path, 'nes', 'Super Game (Europe).bin'))
          .create(recursive: true);
      provider.dispose();
      provider = _NesProvider();
      final usersMe = Completer<void>();
      serve(serverA, usersMe: usersMe);
      await provider.initialize();

      final lookup = provider.findLocalCopyOnceChecked(rom, [
        romRoot.path,
      ], epoch: provider.idEpoch);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      usersMe.complete();
      final found = await lookup;

      expect(found.checked, isTrue);
      expect(found.copy?.filename, 'Super Game (Europe).bin');
    });

    test('a press whose account cannot be checked finds nothing to link or '
        'download', () async {
      await restoreSavedNes();
      await File(p.join(romRoot.path, 'nes', 'Super Game.bin'))
          .create(recursive: true);
      serveBroken();
      await provider.initialize();

      final found = await provider.findLocalCopyOnceChecked(rom, [
        romRoot.path,
      ], epoch: provider.idEpoch);

      expect(found.checked, isFalse);
      expect(found.copy, isNull);
    });

    test('a download waits for the account check', () async {
      await restoreSavedNes();
      final usersMe = Completer<void>();
      RommService.debugUseHttpClient(
        MockClient((request) async {
          requests.add(request.url.path);
          if (request.url.path == '/api/users/me') {
            await usersMe.future;
            return http.Response(
              jsonEncode({'username': 'p', ...serverA}),
              200,
            );
          }
          return http.Response.bytes([1, 2, 3], 200);
        }),
      );
      await provider.initialize();

      final download = provider.downloadRom(rom, romFolders: [romRoot.path]);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(requests.where((path) => path.startsWith('/api/roms/')), isEmpty);

      usersMe.complete();
      expect((await download).status, RommDownloadStatus.completed);
    });

    test('a download whose account cannot be checked does not '
        'start', () async {
      await restoreSavedNes();
      serveBroken();
      await provider.initialize();

      final result = await provider.downloadRom(
        rom,
        romFolders: [romRoot.path],
      );

      expect(result.status, RommDownloadStatus.failed);
      expect(requests.where((path) => path.startsWith('/api/roms/')), isEmpty);
      expect(Directory(p.join(romRoot.path, 'nes')).existsSync(), isFalse);
    });

    test('a server rebuilt while connected forgets what was downloaded under '
        'the old ids', () async {
      var account = serverA;
      RommService.debugUseHttpClient(
        MockClient((request) async {
          return switch (request.url.path) {
            '/api/users/me' => http.Response(
              jsonEncode({'username': 'p', ...account}),
              200,
            ),
            '/api/platforms' => http.Response('[]', 200),
            _ => http.Response.bytes([1, 2, 3], 200),
          };
        }),
      );
      await connectWithKey();
      final download = await provider.downloadRom(
        rom,
        romFolders: [romRoot.path],
      );
      expect(download.status, RommDownloadStatus.completed);
      expect(provider.downloadFor(42), isNotNull);
      expect(provider.downloadedStateFor(42), isTrue);

      account = rebuilt;
      await provider.loadPlatforms();
      await waitFor(() async => provider.accountSwitches == 1);

      expect(provider.downloadFor(42), isNull);
      expect(provider.downloadedStateFor(42), isFalse);
    });

    test('a press whose wait finds the server rebuilt goes no further with the '
        'game read before', () async {
      await File(p.join(romRoot.path, 'nes', 'Super Game.bin'))
          .create(recursive: true);
      final server = _PasswordServer(requests, account: serverA);
      RommService.debugUseHttpClient(server.client);
      expect(
        await provider.connect(
          serverUrl: 'https://romm.local',
          username: 'player',
          password: 'secret',
        ),
        isNull,
      );
      // The game on screen, read from the server as it was.
      final epoch = provider.idEpoch;
      server.rebuild(rebuilt);
      // Its token refused, and the refresh too: the app signs in again.
      await provider.service.getPlatforms();
      final usersMe = server.usersMe = Completer<void>();

      final lookup = provider.findLocalCopyOnceChecked(rom, [
        romRoot.path,
      ], epoch: epoch);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      usersMe.complete();
      final found = await lookup;

      expect(found.checked, isFalse);
      expect(found.copy, isNull);
      expect(provider.accountSwitches, 1);
    });

    test('a download of a game read before the server was found rebuilt does '
        'not start', () async {
      var account = serverA;
      RommService.debugUseHttpClient(
        MockClient((request) async {
          requests.add(request.url.path);
          return switch (request.url.path) {
            '/api/users/me' => http.Response(
              jsonEncode({'username': 'p', ...account}),
              200,
            ),
            '/api/platforms' => http.Response('[]', 200),
            _ => http.Response.bytes([1, 2, 3], 200),
          };
        }),
      );
      await connectWithKey();
      final epoch = provider.idEpoch;
      account = rebuilt;
      await provider.loadPlatforms();
      await waitFor(() async => provider.accountSwitches == 1);
      requests.clear();

      final result = await provider.downloadRom(
        rom,
        romFolders: [romRoot.path],
        epoch: epoch,
      );

      expect(result.status, RommDownloadStatus.failed);
      expect(requests.where((path) => path.startsWith('/api/roms/')), isEmpty);
      // Nor is a copy on disk linked under it.
      expect(
        await provider.linkLocalCopy(
          rom,
          RommLocalCopy(
            system: _nes,
            directory: p.join(romRoot.path, 'nes'),
            filename: 'Super Game.bin',
          ),
          epoch: epoch,
        ),
        RommMappingWriteResult.failed,
      );
      expect(await db.query('app_romm_rom_map'), isEmpty);
    });

    group('a bulk sync', () {
      const nes = RommPlatform(id: 7, name: 'NES', slug: 'nes');

      /// [count] ROMs on the server, each already in the ROM folder under
      /// its own name, so the sync only links them.
      Future<void> serveLibrary(
        int count, {
        Map<String, Object> Function() account = _serverA,
        bool usersMeFails = false,
        bool onDisk = true,
      }) async {
        final roms = [
          for (var i = 0; i < count; i++)
            {
              'id': 100 + i,
              'name': 'Game $i',
              'platform_id': 7,
              'platform_slug': 'nes',
              'fs_name': 'Game $i.bin',
              'fs_name_no_ext': 'Game $i',
              'fs_extension': 'bin',
            },
        ];
        for (var i = 0; i < count && onDisk; i++) {
          await File(p.join(romRoot.path, 'nes', 'Game $i.bin'))
              .create(recursive: true);
        }
        RommService.debugUseHttpClient(
          MockClient((request) async {
            requests.add(request.url.path);
            switch (request.url.path) {
              case '/api/users/me':
                if (usersMeFails) return http.Response('boom', 500);
                return http.Response(
                  jsonEncode({'username': 'p', ...account()}),
                  200,
                );
              case '/api/roms':
                final offset = int.parse(
                  request.url.queryParameters['offset'] ?? '0',
                );
                final limit = int.parse(
                  request.url.queryParameters['limit'] ?? '50',
                );
                return http.Response(
                  jsonEncode({
                    'items': roms.skip(offset).take(limit).toList(),
                    'total': roms.length,
                  }),
                  200,
                );
            }
            return http.Response('[]', 200);
          }),
        );
      }

      Future<int> linkCount() async =>
          (await db.query('app_romm_rom_map')).length;

      test('writes no link while the account is unchecked', () async {
        await restoreSavedNes();
        await serveLibrary(3, usersMeFails: true);
        await provider.initialize();

        await provider.syncSource(
          platform: nes,
          romFolders: [romRoot.path],
          confirm: (_) async => true,
        );

        expect(await linkCount(), 0);
      });

      test('writes no link for games read under a connection since '
          'replaced', () async {
        await serveLibrary(3);
        await connectWithKey();

        await provider.syncSource(
          platform: nes,
          romFolders: [romRoot.path],
          confirm: (_) async {
            // Connected again while the plan was up.
            expect(await connectWithKey(), isNull);
            return true;
          },
        );

        expect(await linkCount(), 0);
      });

      test('downloads none of the games read before the server was found '
          'rebuilt', () async {
        var account = serverA;
        await serveLibrary(3, account: () => account, onDisk: false);
        await connectWithKey();

        await provider.syncSource(
          platform: nes,
          romFolders: [romRoot.path],
          confirm: (_) async {
            // Found rebuilt while the plan was up.
            account = rebuilt;
            await provider.loadPlatforms();
            await waitFor(() async => provider.accountSwitches == 1);
            requests.clear();
            return true;
          },
        );

        expect(
          requests.where((path) => path.startsWith('/api/roms/')),
          isEmpty,
        );
        expect(await linkCount(), 0);
      });

      test('stops writing links once another connection starts', () async {
        await serveLibrary(201);
        await connectWithKey();
        Future<RommException?>? reconnect;

        await provider.syncSource(
          platform: nes,
          romFolders: [romRoot.path],
          confirm: (_) async => true,
          // After the first batch of links.
          onLinked: (_) => reconnect ??= connectWithKey(),
        );
        await reconnect;

        expect(await linkCount(), 200);
      });
    });

    test('a download that outlives its connection writes no link and '
        'removes none', () async {
      provider.service.configure(serverUrl: 'http://romm.test', apiKey: 'k');
      await downloadRow('Old.bin');
      final body = Completer<void>();
      RommService.debugUseHttpClient(
        MockClient((request) async {
          await body.future;
          return http.Response.bytes([1, 2, 3], 200);
        }),
      );

      final download = provider.downloadRom(rom, romFolders: [romRoot.path]);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      // Another connection (here: none) since the download started.
      await provider.initialize();
      body.complete();
      final result = await download;

      expect(result.status, RommDownloadStatus.completed);
      final rows = await db.query('app_romm_rom_map');
      expect(rows.map((row) => row['romname']), ['Old.bin']);
      expect(provider.downloadedStateFor(42), isFalse);
    });

    test('disconnecting stops a download in flight', () async {
      provider.service.configure(serverUrl: 'http://romm.test', apiKey: 'k');
      RommService.debugUseHttpClient(
        MockClient.streaming(
          (request, _) => Completer<http.StreamedResponse>().future,
        ),
      );

      final download = provider.downloadRom(rom, romFolders: [romRoot.path]);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await provider.disconnect();

      final result = await download.timeout(const Duration(seconds: 5));
      expect(result.status, RommDownloadStatus.cancelled);
    });
  });
}

const _nes = SystemModel(
  id: 'sys-nes',
  folderName: 'nes',
  realName: 'Nintendo Entertainment System',
  iconImage: '',
  color: '#000000',
  folders: ['nes'],
);

/// [RommProvider] with every ROM resolving to the NES, so a test doesn't need
/// the systems table.
class _NesProvider extends RommProvider {
  @override
  Future<SystemModel?> resolveSystem(RommRom rom) async => _nes;
}

/// A credential store that runs [onWrite] once, before the first value it
/// keeps: something happening while a connect saves the password.
class _HookBackend extends MemoryBackend {
  Future<void> Function()? onWrite;

  @override
  Future<void> write(String key, String value) async {
    final hook = onWrite;
    onWrite = null;
    await hook?.call();
    await super.write(key, value);
  }
}

/// A RomM that signs in with a password. [rebuild] puts a server rebuilt at
/// the same address in its place: it refuses the tokens the old one issued,
/// the refresh token included, and names another account.
class _PasswordServer {
  _PasswordServer(this.requests, {required this.account});

  final List<String> requests;
  Map<String, Object> account;
  bool _rebuilt = false;

  /// Holds the `/api/users/me` answer until it completes, when set.
  Completer<void>? usersMe;

  void rebuild(Map<String, Object> newAccount) {
    _rebuilt = true;
    account = newAccount;
  }

  MockClient get client => MockClient((request) async {
    requests.add(request.url.path);
    if (request.url.path == '/api/token') {
      final grant = Uri.splitQueryString(request.body)['grant_type'];
      if (_rebuilt && grant == 'refresh_token') {
        return http.Response('', 401);
      }
      return http.Response(
        jsonEncode({
          'access_token': _rebuilt ? 'token-b' : 'token-a',
          'refresh_token': 'refresh',
          'expires': 3600,
        }),
        200,
      );
    }
    if (_rebuilt && request.headers['Authorization'] == 'Bearer token-a') {
      return http.Response('', 401);
    }
    if (request.url.path == '/api/users/me') {
      await usersMe?.future;
      return http.Response(jsonEncode({'username': 'player', ...account}), 200);
    }
    return http.Response('[]', 200);
  });
}

Map<String, Object> _serverA() => const {
  'id': 1,
  'created_at': '2025-03-01T10:00:00+00:00',
};
