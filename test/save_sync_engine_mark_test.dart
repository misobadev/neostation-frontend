import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/models/user.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/logger_service.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/save_sync_engine_mark.dart';
import 'package:neostation/services/save_sync_engine_switch.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_credential_backends.dart';

// NEO-375: a NeoSync account is marked as using the save sync engine once
// this device's switch is on, so its other devices can tell. The server
// never undoes the mark; a request that fails must neither sign the user out
// nor ask again by itself.

/// The NeoSync account server: users by the token their sign-in gives.
class _Server {
  final Map<String, String> tokens = {};

  /// The mark of each user, as the server gives it.
  final Map<String, String> marks = {};

  /// Every request to set the mark, by its token.
  final List<String> asked = [];
  final List<http.Request> requests = [];

  /// Answers a request to set the mark in place of the server.
  FutureOr<http.Response> Function(String id)? onMark;

  int profiles = 0;

  String userJson(String id) => jsonEncode({
    'id': id,
    'username': 'player-$id',
    'email': '$id@example.com',
    'email_verified': true,
    'plan': 'gold',
    'save_sync_engine_at': marks[id],
  });

  http.Client get client => MockClient((request) async {
    if (request.url.path.endsWith('/login')) {
      final email = (jsonDecode(request.body) as Map)['email'] as String;
      final id = email.split('@').first;
      tokens['jwt-$id'] = id;
      return http.Response('{"token":"jwt-$id","user":${userJson(id)}}', 200);
    }
    final token = request.headers['Authorization']!.split(' ').last;
    final id = tokens[token];
    if (id == null) return http.Response('{"error":"unknown"}', 401);
    if (request.url.path == '/auth/me' && request.method == 'GET') {
      profiles++;
      return http.Response(userJson(id), 200);
    }
    requests.add(request);
    asked.add(id);
    final answer = onMark;
    if (answer != null) return answer(id);
    marks[id] = '2026-12-23 10:00:00';
    return http.Response(userJson(id), 200);
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Server server;
  late AuthService auth;
  late SaveSyncEngineSwitch engine;
  late SaveSyncEngineMark mark;
  late int told;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    CredentialStore.debugUseBackends(secure: MemoryBackend(), file: null);
    server = _Server();
    auth = AuthService()..httpClient = server.client;
    engine = SaveSyncEngineSwitch(
      readOn: () async => false,
      storeOn: () async => true,
      engineHasRun: () async => false,
    );
    mark = SaveSyncEngineMark(auth, engineSwitch: engine);
    told = 0;
    auth.addListener(() => told++);
  });

  tearDown(() {
    mark.detach();
    auth.dispose();
    engine.dispose();
    CredentialStore.debugReset();
  });

  Future<void> signIn(String id) async {
    final result = await auth.login('$id@example.com', 'secret12');
    expect(result['success'], isTrue);
  }

  Future<String?> token() => CredentialStore.read('auth_token');

  group('the request', () {
    test('posts to the account with its token, and nothing else', () async {
      await signIn('a');
      expect(await auth.markSaveSyncEngine(), isTrue);
      final request = server.requests.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/auth/me/save-sync-engine');
      expect(request.headers['Authorization'], 'Bearer jwt-a');
      expect(request.body, isEmpty);
    });

    test('gives the user the server\'s mark and keeps the rest, telling the '
        'listeners once', () async {
      await signIn('a');
      final before = auth.currentUser!.toJson();
      told = 0;
      await auth.markSaveSyncEngine();
      expect(auth.currentUser!.toJson(), {
        ...before,
        'save_sync_engine_at': '2026-12-23 10:00:00',
      });
      expect(told, 1);
    });

    for (final (what, response) in [
      ('no body', http.Response('', 204)),
      ('a body that isn\'t JSON', http.Response('ok', 200)),
      ('no time', http.Response('{"success":true}', 201)),
      ('an empty time', http.Response('{"save_sync_engine_at":""}', 200)),
      ('a list', http.Response('[]', 200)),
    ]) {
      test('takes a success with $what as marked', () async {
        await signIn('a');
        server.onMark = (_) => response;
        expect(await auth.markSaveSyncEngine(), isTrue);
        expect(auth.currentUser!.usesSaveSyncEngine, isTrue);
      });
    }

    for (final status in [302, 400, 401, 403, 404, 429, 500]) {
      test('that is answered $status changes nothing and tells '
          'nobody', () async {
        await signIn('a');
        told = 0;
        server.onMark = (_) => http.Response(
          '{"error":"no","save_sync_engine_at":"2026"}',
          status,
        );
        expect(await auth.markSaveSyncEngine(), isFalse);
        expect(auth.isLoggedIn, isTrue);
        expect(auth.currentUser!.usesSaveSyncEngine, isFalse);
        expect(await token(), 'jwt-a');
        expect(told, 0);
      });
    }

    test('that can\'t be sent changes nothing and tells nobody', () async {
      await signIn('a');
      told = 0;
      server.onMark = (_) => throw const SocketException('unreachable');
      expect(await auth.markSaveSyncEngine(), isFalse);
      expect(auth.isLoggedIn, isTrue);
      expect(await token(), 'jwt-a');
      expect(told, 0);
    });

    test('that is never answered ends', () async {
      final slow = AuthService(requestTimeout: const Duration(milliseconds: 20))
        ..httpClient = server.client;
      addTearDown(slow.dispose);
      await slow.login('a@example.com', 'secret12');
      server.onMark = (_) => Completer<http.Response>().future;
      expect(await slow.markSaveSyncEngine(), isFalse);
    });

    test('is not sent when signed out', () async {
      expect(await auth.markSaveSyncEngine(), isFalse);
      await signIn('a');
      await auth.logout();
      expect(await auth.markSaveSyncEngine(), isFalse);
      expect(server.asked, isEmpty);
    });

    test('is not sent with a token whose user isn\'t known yet', () async {
      server.tokens['jwt-a'] = 'a';
      await CredentialStore.write('auth_token', 'jwt-a');
      expect(await auth.markSaveSyncEngine(), isFalse);
      expect(server.asked, isEmpty);
    });

    test('is not sent when the session ends as the token is read', () async {
      final store = _HeldReads();
      CredentialStore.debugUseBackends(secure: store, file: null);
      await signIn('a');
      final held = store.hold = Completer<void>();
      final marking = auth.markSaveSyncEngine();
      await pumpEventQueue();
      final leaving = auth.logout();
      held.complete();
      expect(await marking, isFalse);
      await leaving;
      expect(server.asked, isEmpty);
    });

    test('answered after signing out leaves the session signed out', () async {
      await signIn('a');
      final answer = Completer<http.Response>();
      server.onMark = (_) => answer.future;
      final marking = auth.markSaveSyncEngine();
      await pumpEventQueue();
      await auth.logout();
      told = 0;
      answer.complete(http.Response(server.userJson('a'), 200));
      expect(await marking, isFalse);
      expect(auth.currentUser, isNull);
      expect(auth.isLoggedIn, isFalse);
      expect(told, 0);
    });

    test('answered after the same user signed in again is left to the new '
        'session\'s own profile', () async {
      await signIn('a');
      final answer = Completer<http.Response>();
      server.onMark = (_) => answer.future;
      final marking = auth.markSaveSyncEngine();
      await pumpEventQueue();
      await auth.logout();
      await signIn('a');
      told = 0;
      answer.complete(http.Response('', 200));
      expect(await marking, isFalse);
      expect(auth.currentUser!.usesSaveSyncEngine, isFalse);
      expect(told, 0);
    });

    test(
      'answered after the profile named another user marks nobody',
      () async {
        await signIn('a');
        final answer = Completer<http.Response>();
        server.onMark = (_) => answer.future;
        final marking = auth.markSaveSyncEngine();
        await pumpEventQueue();
        server.tokens['jwt-a'] = 'b';
        await auth.getProfile();
        told = 0;
        answer.complete(http.Response('', 200));
        expect(await marking, isFalse);
        expect(auth.currentUser!.id, 'b');
        expect(auth.currentUser!.usesSaveSyncEngine, isFalse);
        expect(told, 0);
      },
    );

    test('logs no token, account or answer', () async {
      await signIn('a');
      LoggerService.instance.startCapture();
      server.onMark = (_) =>
          http.Response('{"error":"a@example.com jwt-a player-a"}', 403);
      await auth.markSaveSyncEngine();
      server.onMark = (_) =>
          throw const FormatException('a@example.com jwt-a player-a');
      await auth.markSaveSyncEngine();
      final logged = LoggerService.instance.takeCapture();
      expect(logged, hasLength(2));
      for (final line in logged) {
        expect(line, isNot(contains('example.com')));
        expect(line, isNot(contains('jwt-a')));
        expect(line, isNot(contains('player-a')));
      }
    });
  });

  group('the mark', () {
    test('is not sent while the switch is off', () async {
      mark.attach();
      await signIn('a');
      await auth.getProfile();
      await pumpEventQueue();
      expect(server.asked, isEmpty);
    });

    test('is sent once, for a session signed in before', () async {
      await signIn('a');
      await engine.turnOn();
      mark.attach();
      await pumpEventQueue();
      expect(server.asked, ['a']);
      expect(auth.currentUser!.usesSaveSyncEngine, isTrue);
      await auth.getProfile();
      await auth.getProfile();
      await pumpEventQueue();
      expect(server.asked, ['a']);
    });

    test('is sent when the switch is turned on', () async {
      await signIn('a');
      mark.attach();
      await pumpEventQueue();
      expect(server.asked, isEmpty);
      await engine.turnOn();
      await pumpEventQueue();
      expect(server.asked, ['a']);
    });

    test('is sent at the next sign-in', () async {
      await engine.turnOn();
      mark.attach();
      await pumpEventQueue();
      expect(server.asked, isEmpty);
      await signIn('a');
      await pumpEventQueue();
      expect(server.asked, ['a']);
    });

    test('is not sent for an account already marked', () async {
      server.marks['a'] = 'any value';
      await engine.turnOn();
      mark.attach();
      await signIn('a');
      await auth.getProfile();
      await pumpEventQueue();
      expect(server.asked, isEmpty);
    });

    test('that fails is not asked again until the next profile read, and the '
        'session stays', () async {
      server.onMark = (_) => http.Response('{"error":"no"}', 401);
      await engine.turnOn();
      mark.attach();
      await signIn('a');
      await pumpEventQueue();
      expect(server.asked, ['a']);
      expect(auth.isLoggedIn, isTrue);

      await auth.getProfile();
      await pumpEventQueue();
      expect(server.asked, ['a', 'a']);

      server.onMark = null;
      await auth.getProfile();
      await pumpEventQueue();
      expect(server.asked, ['a', 'a', 'a']);
      expect(auth.currentUser!.usesSaveSyncEngine, isTrue);
    });

    test('is asked for once while a request is under way', () async {
      final answer = Completer<http.Response>();
      server.onMark = (_) => answer.future;
      await engine.turnOn();
      mark.attach();
      await signIn('a');
      await auth.getProfile();
      await auth.getProfile();
      await pumpEventQueue();
      expect(server.asked, ['a']);
      answer.complete(http.Response('{"error":"no"}', 500));
      await pumpEventQueue();
      expect(server.asked, ['a'], reason: 'only at the next notification');
    });

    test('of another account signing in is its own', () async {
      await engine.turnOn();
      mark.attach();
      await signIn('a');
      await pumpEventQueue();
      await auth.logout();
      await signIn('b');
      await pumpEventQueue();
      expect(server.asked, ['a', 'b']);
      expect(auth.currentUser!.usesSaveSyncEngine, isTrue);
    });

    for (final (how, response) in [
      ('succeeds', http.Response('', 200)),
      ('fails', http.Response('{"error":"no"}', 500)),
    ]) {
      for (final id in ['b', 'a']) {
        test(
          'of ${id == 'a' ? 'the same account signing in again' : 'an '
                    'account signing in'} while the last session\'s request is '
          'under way is sent after it $how',
          () async {
            final answer = Completer<http.Response>();
            server.onMark = (_) => answer.future;
            await engine.turnOn();
            mark.attach();
            await signIn('a');
            await pumpEventQueue();
            expect(server.asked, ['a']);

            await auth.logout();
            await signIn(id);
            await pumpEventQueue();
            expect(server.asked, ['a'], reason: 'one at a time');

            server.onMark = null;
            answer.complete(response);
            await pumpEventQueue();
            expect(server.asked, ['a', id]);
            expect(auth.currentUser!.id, id);
            expect(auth.currentUser!.usesSaveSyncEngine, isTrue);
          },
        );
      }
    }

    test('of an account already marked, signing in while the last session\'s '
        'request is under way, is not sent', () async {
      final answer = Completer<http.Response>();
      server.onMark = (_) => answer.future;
      server.marks['b'] = '2026-12-01';
      await engine.turnOn();
      mark.attach();
      await signIn('a');
      await pumpEventQueue();
      await auth.logout();
      await signIn('b');
      answer.complete(http.Response('', 200));
      await pumpEventQueue();
      expect(server.asked, ['a']);
    });

    test('signing out while its request is under way sends nothing '
        'more', () async {
      final answer = Completer<http.Response>();
      server.onMark = (_) => answer.future;
      await engine.turnOn();
      mark.attach();
      await signIn('a');
      await pumpEventQueue();
      await auth.logout();
      answer.complete(http.Response('', 200));
      await pumpEventQueue();
      expect(server.asked, ['a']);
      expect(auth.currentUser, isNull);
    });
  });

  group("a user's mark", () {
    User user(Object? at) =>
        User.fromJson({'id': 1, 'save_sync_engine_at': at});

    test('is any text the server gives, kept as sent', () {
      const at = '2026-12-23 10:00:00';
      expect(user(at).saveSyncEngineAt, at);
      expect(user('not a date').usesSaveSyncEngine, isTrue);
      for (final odd in [false, true, 0, 1766484000, <String, Object>{}]) {
        expect(user(odd).usesSaveSyncEngine, isFalse, reason: '$odd');
      }
      expect(user(null).usesSaveSyncEngine, isFalse);
      expect(user('').usesSaveSyncEngine, isFalse);
      expect(User.fromJson({'id': 1}).usesSaveSyncEngine, isFalse);
    });

    test('survives toJson', () {
      expect(User.fromJson(user('x').toJson()).saveSyncEngineAt, 'x');
      expect(User.fromJson(user(null).toJson()).saveSyncEngineAt, isNull);
    });
  });
}

/// A [MemoryBackend] whose reads wait on [hold] when it is set.
class _HeldReads extends MemoryBackend {
  Completer<void>? hold;

  @override
  Future<String?> read(String key) async {
    final value = await super.read(key);
    await hold?.future;
    return value;
  }
}
