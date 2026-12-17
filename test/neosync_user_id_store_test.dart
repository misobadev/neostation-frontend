import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:neostation/models/user.dart';
import 'package:neostation/services/credential_store.dart';
import 'package:neostation/services/neosync/auth_service.dart';
import 'package:neostation/services/neosync/neosync_device_info.dart';
import 'package:neostation/sync/engine/sync_scope.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'fake_credential_backends.dart';

/// Works like [MemoryBackend], but while [refuse] is set every write throws,
/// as a keyring and a file store that both refuse do.
class _RefusingBackend extends MemoryBackend {
  bool refuse = true;

  @override
  Future<void> write(String key, String value) async {
    if (refuse) throw Exception('keyring: write refused');
    return super.write(key, value);
  }
}

/// Passes every call to [inner], but its reads fail while [fail] is set, as a
/// keystore not ready yet after a cold boot does.
class _FailingReads extends MemoryBackend {
  _FailingReads(this.inner);

  final MemoryBackend inner;
  bool fail = true;

  @override
  Future<String?> read(String key) {
    if (fail) throw Exception('keystore: not ready');
    return inner.read(key);
  }

  @override
  Future<void> write(String key, String value) => inner.write(key, value);

  @override
  Future<void> delete(String key) => inner.delete(key);
}

/// Works like [MemoryBackend], and records the key of every call made to it.
class _CountingBackend extends MemoryBackend {
  final List<String> keys = [];

  @override
  Future<String?> read(String key) {
    keys.add(key);
    return super.read(key);
  }

  @override
  Future<void> write(String key, String value) {
    keys.add(key);
    return super.write(key, value);
  }

  @override
  Future<void> delete(String key) {
    keys.add(key);
    return super.delete(key);
  }
}

// NEO-318: the sync engine keeps its records per account, so it needs the
// NeoSync user's id while offline too. Signing in already returns the id; it
// lived only in memory until now. It is not a secret, so it is kept in the
// preferences, out of the keyring: on Linux every keyring call runs on the
// window's thread, and a keyring that stalls freezes the window.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  String userJson(Object id) => jsonEncode({
    'id': id,
    'username': 'player$id',
    'email': 'player$id@example.com',
    'email_verified': true,
    'plan': 'free',
  });

  /// Answers the login with a token and the user [id], and the profile with
  /// the user [profileId] (or [id]).
  http.Client server(Object id, {Object? profileId}) => MockClient((
    request,
  ) async {
    if (request.url.path.endsWith('/login')) {
      return http.Response('{"token":"jwt-$id","user":${userJson(id)}}', 200);
    }
    return http.Response(userJson(profileId ?? id), 200);
  });

  http.Client offline(List<String> requests) => MockClient((request) async {
    requests.add(request.url.path);
    throw const SocketException('Network is unreachable');
  });

  late _CountingBackend store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store = _CountingBackend();
    CredentialStore.debugUseBackends(secure: store, file: null);
  });

  tearDown(CredentialStore.debugReset);

  AuthService service(http.Client client) {
    final auth = AuthService()..httpClient = client;
    addTearDown(auth.dispose);
    return auth;
  }

  /// The id stored for the token this install holds, once [auth]'s pending
  /// writes have landed.
  Future<String?> kept(AuthService auth) async {
    await auth.debugUserIdWrite;
    await pumpEventQueue();
    return auth.storedUserId();
  }

  /// What the preferences hold under the key, whatever it is stored for.
  Future<String?> raw() async =>
      (await SharedPreferences.getInstance()).getString(neoSyncUserIdKey);

  test('the key is kept next to the device id', () {
    expect(neoSyncUserIdKey, 'neosync_user_id');
    expect(neoSyncUserIdKey, isNot(neoSyncDeviceIdKey));
  });

  group("the NeoSync user's id", () {
    test('is stored when signing in', () async {
      final auth = service(server(42));

      final result = await auth.login('p@example.com', 'secret12');

      expect(result['success'], isTrue);
      expect(await kept(auth), '42');
      expect(await auth.storedUserId(), '42');
    });

    test('is stored when the profile is read', () async {
      await CredentialStore.write('auth_token', 'stored-jwt');
      final auth = service(server(7));

      expect((await auth.getProfile())['success'], isTrue);

      expect(await kept(auth), '7');
    });

    test('is stored when a restored session is confirmed', () async {
      await CredentialStore.write('auth_token', 'stored-jwt');
      final auth = service(server('a1b2'));

      expect(await auth.restoreSession(), SessionRestore.live);

      expect(await kept(auth), 'a1b2');
    });

    test('is overwritten by another account', () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');
      expect(await kept(auth), '42');

      auth.httpClient = server(43);
      await auth.login('q@example.com', 'secret12');

      expect(await kept(auth), '43');
      expect(await auth.storedUserId(), '43');
    });

    test('is overwritten when the profile names another user', () async {
      final auth = service(server(42, profileId: 43));
      await auth.login('p@example.com', 'secret12');

      await auth.getProfile();

      expect(await kept(auth), '43');
    });

    test('is removed at sign-out', () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');
      expect(await kept(auth), '42');

      await auth.logout();

      expect(await kept(auth), isNull);
      expect(await raw(), isNull, reason: 'removed, to keep things tidy');
    });

    test('a profile answer with no id leaves the stored id alone', () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');
      expect(await kept(auth), '42');
      auth.httpClient = MockClient(
        (_) async => http.Response('{"username":"player"}', 200),
      );

      expect((await auth.getProfile())['success'], isTrue);

      expect(await kept(auth), '42');
    });

    test('is stored again when the same user signs back in', () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');
      expect(await kept(auth), '42');
      await auth.logout();
      expect(await kept(auth), isNull);

      await auth.login('p@example.com', 'secret12');

      expect(await kept(auth), '42');
    });

    test('signing out and in as another user, without waiting, keeps the '
        'new user', () async {
      final auth = service(server('A'));
      await auth.login('a@example.com', 'secret12');
      await auth.logout();
      auth.httpClient = server('B');
      await auth.login('b@example.com', 'secret12');

      expect(await kept(auth), 'B');
    });

    test('a listener that signs out on sign-in leaves no id', () async {
      final auth = service(server(42));
      var signedOut = false;
      auth.addListener(() {
        if (auth.isLoggedIn && !signedOut) {
          signedOut = true;
          auth.logout();
        }
      });

      await auth.login('p@example.com', 'secret12');
      await pumpEventQueue();

      expect(auth.isLoggedIn, isFalse);
      expect(await kept(auth), isNull);
    });

    test('signing in, reading the profile and signing out never ask the '
        'keyring about it', () async {
      final auth = service(server(42, profileId: 43));

      await auth.login('p@example.com', 'secret12');
      await auth.getProfile();
      expect(await kept(auth), '43');
      await auth.storedUserId();
      await auth.syncScope();
      await auth.logout();
      await kept(auth);

      expect(store.keys, contains('auth_token'));
      expect(store.keys, isNot(contains(neoSyncUserIdKey)));
    });
  });

  group('the stored id is read once a session', () {
    // Offline, no profile read names the user, so every NeoSync record read
    // asks for the stored id; the keyring is read once, not at each one.
    test('asking again reads the token once', () async {
      final first = service(server(42));
      await first.login('p@example.com', 'secret12');
      expect(await kept(first), '42');
      // A restart while the server can't be reached.
      final auth = service(offline([]));
      store.keys.clear();

      for (var i = 0; i < 3; i++) {
        expect(await auth.storedUserId(), '42');
        expect((await auth.syncScope())?.key, 'neosync-user:42');
      }

      expect(store.keys.where((key) => key == 'auth_token'), hasLength(1));
    });

    test('a sign-out, then a sign-in as another user, reads afresh', () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');
      expect(await kept(auth), '42');

      await auth.logout();
      expect(await auth.storedUserId(), isNull);

      auth.httpClient = server(7);
      await auth.login('q@example.com', 'secret12');
      expect(await kept(auth), '7');
    });

    test('asks made together share one read', () async {
      final first = service(server(42));
      await first.login('p@example.com', 'secret12');
      expect(await kept(first), '42');
      final auth = service(offline([]));
      store.keys.clear();

      final answers = await Future.wait([
        auth.storedUserId(),
        auth.storedUserId(),
        auth.storedUserId(),
      ]);

      expect(answers, ['42', '42', '42']);
      expect(store.keys.where((key) => key == 'auth_token'), hasLength(1));
    });

    test('a read that failed is tried again', () async {
      final first = service(server(42));
      await first.login('p@example.com', 'secret12');
      expect(await kept(first), '42');
      final keyring = _RefusingBackend()..refuse = false;
      await keyring.write('auth_token', 'jwt-42');
      final failing = _FailingReads(keyring);
      CredentialStore.debugUseBackends(secure: failing, file: null);
      final auth = service(offline([]));

      expect(await auth.storedUserId(), isNull, reason: 'the store failed');
      failing.fail = false;

      expect(await auth.storedUserId(), '42');
    });

    test('a token the server rejects gives no id at once', () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');
      expect(await kept(auth), '42');

      auth.httpClient = MockClient((_) async => http.Response('{}', 401));
      await auth.restoreSession();

      expect(await auth.storedUserId(), isNull);
      expect(await auth.syncScope(), isNull);
    });

    test('an id stored after a first ask that found none is read', () async {
      await CredentialStore.write('auth_token', 'stored-jwt');
      final auth = service(server(42));
      expect(await auth.storedUserId(), isNull);

      await auth.getProfile();

      expect(await kept(auth), '42');
    });
  });

  group('the stored id belongs to the stored token', () {
    test(
      'a token kept for the session only gives no id after a restart',
      () async {
        final refusing = _RefusingBackend();
        CredentialStore.debugUseBackends(secure: refusing, file: null);
        final auth = service(server(42));
        final result = await auth.login('p@example.com', 'secret12');
        expect(result['tokenPersisted'], isFalse);
        expect(await kept(auth), '42', reason: 'the token lives this session');

        // A restart: the session copy of the token is gone.
        CredentialStore.debugUseBackends(secure: refusing, file: null);
        final restarted = service(offline([]));

        expect(await CredentialStore.read('auth_token'), isNull);
        expect(await restarted.storedUserId(), isNull);
        expect(await restarted.syncScope(), isNull);
      },
    );

    test("a sign-in whose token can't be kept never pairs its id with the "
        "old token", () async {
      final keyring = _RefusingBackend()..refuse = false;
      CredentialStore.debugUseBackends(secure: keyring, file: null);
      final auth = service(server('A'));
      await auth.login('a@example.com', 'secret12');
      expect(await kept(auth), 'A');

      keyring.refuse = true;
      auth.httpClient = server('B');
      await auth.login('b@example.com', 'secret12');
      expect(await kept(auth), 'B', reason: "B's token lives this session");

      // A restart: the keyring still holds A's token, the preferences B's id.
      CredentialStore.debugUseBackends(secure: keyring, file: null);
      final restarted = service(offline([]));

      expect(await CredentialStore.read('auth_token'), 'jwt-A');
      expect(await restarted.storedUserId(), isNull);
    });

    test("a stale profile answer for the last user doesn't stand for the "
        'new one', () async {
      final auth = service(server('A'));
      await auth.login('a@example.com', 'secret12');
      expect(await kept(auth), 'A');

      final staleAnswer = Completer<http.Response>();
      var profileReads = 0;
      auth.httpClient = MockClient((request) {
        if (request.url.path.endsWith('/login')) {
          return Future.value(
            http.Response('{"token":"jwt-B","user":${userJson('B')}}', 200),
          );
        }
        profileReads++;
        if (profileReads == 1) return staleAnswer.future;
        return Future.value(http.Response(userJson('B'), 200));
      });

      final staleRead = auth.getProfile();
      await pumpEventQueue();
      await auth.login('b@example.com', 'secret12');
      expect(await kept(auth), 'B');
      staleAnswer.complete(http.Response(userJson('A'), 200));
      await staleRead;

      expect(await CredentialStore.read('auth_token'), 'jwt-B');
      // The answer for A was sent before B signed in: it is dropped.
      expect(auth.currentUser?.id, 'B');
      expect((await auth.syncScope())?.key, 'neosync-user:B');
      expect(await kept(auth), 'B');

      await auth.getProfile();

      expect(await kept(auth), 'B');
    });

    test(
      'a value stored without a token fingerprint reads as nothing',
      () async {
        SharedPreferences.setMockInitialValues({neoSyncUserIdKey: '42'});
        await CredentialStore.write('auth_token', 'jwt-42');

        expect(await service(offline([])).storedUserId(), isNull);
      },
    );

    test('a sign-in as another user whose id is lost leaves no id, not the '
        "last user's", () async {
      final auth = service(server('A'));
      await auth.login('a@example.com', 'secret12');
      expect(await kept(auth), 'A');

      // The answer names no id, as if the write of B's had never landed.
      auth.httpClient = MockClient(
        (_) async => http.Response(
          '{"token":"jwt-B","user":{"username":"b","email_verified":true}}',
          200,
        ),
      );
      expect(
        (await auth.login('b@example.com', 'secret12'))['success'],
        isTrue,
      );

      expect(await CredentialStore.read('auth_token'), 'jwt-B');
      expect(await kept(auth), isNull);
      expect(await auth.syncScope(), isNull);
    });

    test('a refused sign-in leaves the id with its token', () async {
      final auth = service(server('A'));
      await auth.login('a@example.com', 'secret12');
      expect(await kept(auth), 'A');

      auth.httpClient = MockClient(
        (_) async => http.Response('{"error":"Invalid credentials"}', 401),
      );
      expect((await auth.login('b@example.com', 'wrong'))['success'], isFalse);

      expect(await CredentialStore.read('auth_token'), 'jwt-A');
      expect(await kept(auth), 'A');
    });
  });

  group('reading the stored id', () {
    test('needs no network', () async {
      final first = service(server(42));
      await first.login('p@example.com', 'secret12');
      expect(await kept(first), '42');

      final requests = <String>[];
      final restarted = service(offline(requests));

      expect(await restarted.storedUserId(), '42');
      expect(requests, isEmpty);
    });

    test(
      "gives nothing, without throwing, when the token can't be read",
      () async {
        final first = service(server(42));
        await first.login('p@example.com', 'secret12');
        expect(await kept(first), '42');

        CredentialStore.debugUseBackends(secure: BrokenBackend(), file: null);

        expect(await service(offline([])).storedUserId(), isNull);
      },
    );

    test('gives nothing when nothing is stored', () async {
      expect(await service(offline([])).storedUserId(), isNull);
    });

    test('gives nothing for an empty value', () async {
      SharedPreferences.setMockInitialValues({neoSyncUserIdKey: ''});
      expect(await service(offline([])).storedUserId(), isNull);
    });
  });

  group("the session's sync scope", () {
    test("is the signed-in user's", () async {
      final auth = service(server(42));
      await auth.login('p@example.com', 'secret12');

      final scope = await auth.syncScope();

      expect(scope?.key, SyncScope.neoSync('42').key);
      expect(scope?.provider, SyncScopeProvider.neoSync);
    });

    test("is the stored user's while the server can't be reached", () async {
      final first = service(server(42));
      await first.login('p@example.com', 'secret12');
      expect(await kept(first), '42');
      final restarted = service(offline([]));
      expect(await restarted.restoreSession(), SessionRestore.unreachable);

      expect((await restarted.syncScope())?.key, 'neosync-user:42');
    });

    for (final status in [401, 403]) {
      test('is gone once the server rejects the token ($status)', () async {
        final first = service(server(42));
        await first.login('p@example.com', 'secret12');
        expect(await kept(first), '42');
        final restarted = service(
          MockClient((_) async => http.Response('{"error":"expired"}', status)),
        );

        expect(await restarted.restoreSession(), SessionRestore.none);

        expect(await CredentialStore.read('auth_token'), isNull);
        expect(await kept(restarted), isNull);
        expect(await raw(), isNull, reason: 'removed, to keep things tidy');
        expect(await restarted.syncScope(), isNull);
        expect(store.keys, isNot(contains(neoSyncUserIdKey)));
      });
    }

    test("stays the stored user's when the server errs", () async {
      final first = service(server(42));
      await first.login('p@example.com', 'secret12');
      expect(await kept(first), '42');
      final restarted = service(
        MockClient((_) async => http.Response('{"error":"down"}', 503)),
      );

      expect(await restarted.restoreSession(), SessionRestore.unreachable);

      expect((await restarted.syncScope())?.key, 'neosync-user:42');
    });

    test('is nothing with no user at all', () async {
      expect(await service(offline([])).syncScope(), isNull);
    });
  });

  test('a keyring that cannot keep anything still signs in and keeps the '
      'id', () async {
    CredentialStore.debugUseBackends(secure: BrokenBackend(), file: null);
    final auth = service(server(42));

    final result = await auth.login('p@example.com', 'secret12');

    expect(result['success'], isTrue);
    expect(result['tokenPersisted'], isFalse);
    expect(auth.isLoggedIn, isTrue);
    expect(await kept(auth), '42');
  });

  test('signing in returns what it always did', () async {
    final auth = service(server(42, profileId: 43));

    final login = await auth.login('p@example.com', 'secret12');
    final profile = await auth.getProfile();

    expect(login.keys.toSet(), {
      'success',
      'message',
      'emailVerified',
      'user',
      'tokenPersisted',
    });
    expect(login['tokenPersisted'], isTrue);
    expect((login['user'] as User).id, '42');
    expect(profile.keys.toSet(), {'success', 'user'});
    expect((profile['user'] as User).id, '43');
  });

  test('signing in notifies listeners exactly as before', () async {
    final auth = service(server(42));
    var notified = 0;
    auth.addListener(() => notified++);

    await auth.login('p@example.com', 'secret12');
    expect(notified, 1);

    await auth.getProfile();
    expect(notified, 2);

    await auth.logout();
    expect(notified, 3);
  });
}
