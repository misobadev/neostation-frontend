import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/romm_account.dart';
import 'package:neostation/sync/engine/sync_scope.dart';

// NEO-318: which account or server a sync record was made with. RomM keeps the
// scope string it already writes, so the links set aside under it carry over
// as they are; NeoSync's is the signed-in user's id.
void main() {
  final created = DateTime.utc(2025, 3, 14, 9, 26, 53);
  final account = RommAccount(id: 7, createdAt: created);

  SyncScope rommAt(int id, DateTime? time) =>
      SyncScope.romm(RommAccount(id: id, createdAt: time));

  group('a RomM scope', () {
    test("is the account's own scope string", () {
      final scope = SyncScope.romm(account);
      expect(scope.key, account.scope);
      expect(
        scope.key,
        'romm-account:7@${created.millisecondsSinceEpoch ~/ 1000}',
      );
      expect(scope.provider, SyncScopeProvider.romm);
    });

    test('reads back from its key, with or without a time', () {
      for (final key in [
        account.scope,
        const RommAccount(id: 7).scope,
        'romm-account:-1@-30',
      ]) {
        final parsed = SyncScope.parse(key);
        expect(parsed, isNotNull, reason: key);
        expect(parsed!.key, key);
        expect(parsed.provider, SyncScopeProvider.romm);
      }
    });

    test('is the same account a whole number of quarter hours apart', () {
      final scope = SyncScope.romm(account);
      for (final apart in [
        const Duration(minutes: 15),
        const Duration(hours: 2),
        const Duration(hours: -5, minutes: -45),
        const Duration(hours: 14),
      ]) {
        expect(
          scope.sameAs(rommAt(7, created.add(apart))),
          isTrue,
          reason: '$apart',
        );
      }
    });

    test('is the same account when either has no time', () {
      expect(SyncScope.romm(account).sameAs(rommAt(7, null)), isTrue);
      expect(rommAt(7, null).sameAs(SyncScope.romm(account)), isTrue);
    });

    test('is another account under another id', () {
      expect(SyncScope.romm(account).sameAs(rommAt(8, created)), isFalse);
      expect(rommAt(7, null).sameAs(rommAt(8, null)), isFalse);
    });

    test('is another account when the times are not quarter hours apart', () {
      final scope = SyncScope.romm(account);
      expect(
        scope.sameAs(rommAt(7, created.add(const Duration(seconds: 7)))),
        isFalse,
      );
      expect(
        scope.sameAs(rommAt(7, created.add(const Duration(minutes: 20)))),
        isFalse,
      );
      expect(
        scope.sameAs(rommAt(7, created.add(const Duration(hours: 15)))),
        isFalse,
        reason: 'no time zone is 15 hours from UTC',
      );
    });
  });

  group('a NeoSync scope', () {
    test('is the user id under its own prefix', () {
      final scope = SyncScope.neoSync('42');
      expect(scope.key, 'neosync-user:42');
      expect(scope.provider, SyncScopeProvider.neoSync);
    });

    test('reads back from its key', () {
      for (final id in ['42', 'a1b2c3d4-0000-4000-8000-123456789abc', 'x:y']) {
        final key = SyncScope.neoSync(id).key;
        final parsed = SyncScope.parse(key);
        expect(parsed, isNotNull, reason: key);
        expect(parsed!.key, key);
        expect(parsed.provider, SyncScopeProvider.neoSync);
        expect(parsed.sameAs(SyncScope.neoSync(id)), isTrue);
      }
    });

    test('is the same user only for the same id', () {
      expect(SyncScope.neoSync('42').sameAs(SyncScope.neoSync('42')), isTrue);
      expect(SyncScope.neoSync('42').sameAs(SyncScope.neoSync('43')), isFalse);
    });

    test('refuses an empty or blank id', () {
      expect(() => SyncScope.neoSync(''), throwsArgumentError);
      expect(() => SyncScope.neoSync(' 42'), throwsArgumentError);
      expect(() => SyncScope.neoSync('4 2'), throwsArgumentError);
    });
  });

  group('across providers', () {
    test('a RomM account and a NeoSync user are never the same', () {
      final romm = SyncScope.romm(const RommAccount(id: 42));
      final neoSync = SyncScope.neoSync('42');
      expect(romm.sameAs(neoSync), isFalse);
      expect(neoSync.sameAs(romm), isFalse);
      expect(romm.key, isNot(neoSync.key));
    });

    test('a NeoSync id spelled like a RomM scope stays NeoSync', () {
      final scope = SyncScope.neoSync('romm-account:42');
      expect(SyncScope.parse(scope.key)!.provider, SyncScopeProvider.neoSync);
      expect(scope.sameAs(SyncScope.romm(const RommAccount(id: 42))), isFalse);
    });
  });

  test('anything unknown or malformed reads as nothing', () {
    for (final key in [
      '',
      'romm-account:',
      'romm-account:x',
      'romm-account:7@',
      'romm-account:7@x',
      'romm-account:7@1@2',
      ' romm-account:7',
      'romm-account:7 ',
      'ROMM-ACCOUNT:7',
      'romm-account:99999999999999999999',
      'romm-account:1@99999999999999999999',
      'romm-account:1@-99999999999999999999',
      'romm-account:01',
      'romm-account:7@01700000000',
      'romm-account:-0',
      'romm-account:7@-0',
      'romm-account:+7',
      'neosync-user:',
      'neosync-user: 42',
      'neosync-user:4 2',
      'neosync:42',
      'NEOSYNC-USER:42',
      'local_storage:1',
      '42',
    ]) {
      expect(SyncScope.parse(key), isNull, reason: "'$key'");
    }
  });

  test('a time too large to read is not taken for no time', () {
    // Read as "no time", it would match every account with the same id.
    expect(SyncScope.parse('romm-account:1@99999999999999999999'), isNull);
    expect(SyncScope.parse('romm-account:1@1700000000'), isNotNull);
    expect(
      RommAccount.sameAccount(
        'romm-account:1@99999999999999999999',
        'romm-account:1@1700000000',
      ),
      isTrue,
      reason: "RomM's own comparison is left as it was",
    );
  });

  test('no user id reaches a string that may be logged', () {
    const id = 'a1b2c3d4-secret';
    expect(SyncScope.neoSync(id).toString(), isNot(contains(id)));
    expect(SyncScope.neoSync(id).toString(), contains('neoSync'));
    expect(SyncScope.romm(account).toString(), isNot(contains('7')));
    expect(
      () => SyncScope.neoSync('$id x'),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.toString(),
          'text',
          isNot(contains(id)),
        ),
      ),
    );
  });

  test('== is plain equality of the key, not the tolerant match', () {
    final scope = SyncScope.romm(account);
    final shifted = rommAt(7, created.add(const Duration(hours: 1)));
    expect(scope.sameAs(shifted), isTrue);
    expect(scope == shifted, isFalse);
    expect(scope, SyncScope.parse(account.scope));
    expect(scope.hashCode, SyncScope.parse(account.scope).hashCode);
    expect(SyncScope.neoSync('42'), SyncScope.parse('neosync-user:42'));
  });
}
