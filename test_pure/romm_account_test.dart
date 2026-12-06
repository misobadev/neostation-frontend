import 'package:neostation/models/romm_account.dart';
import 'package:test/test.dart';

// NEO-311: RomM game ids belong to one server, and RomM has no server id. The
// account a user signs in with (its id and the time it was created) is what
// tells NeoStation that the links it holds were made on this server: a
// different server, or the same one rebuilt, has its accounts created anew.
void main() {
  group('RommAccount.fromJson', () {
    test('reads the id and the creation time of a RomM 5 account', () {
      final account = RommAccount.fromJson({
        'id': 1,
        'username': 'admin',
        'created_at': '2026-12-01T00:13:28+00:00',
      });

      expect(account, isNotNull);
      expect(account!.id, 1);
      expect(account.createdAt, DateTime.utc(2026, 12, 1, 0, 13, 28));
    });

    test('reads a RomM 4 time, sent without a time zone, as UTC', () {
      final account = RommAccount.fromJson({
        'id': 3,
        'created_at': '2025-02-10T08:00:05',
      });

      expect(account!.createdAt, DateTime.utc(2025, 2, 10, 8, 0, 5));
    });

    test('an id sent as text is read', () {
      final account = RommAccount.fromJson({
        'id': '7',
        'created_at': '2026-01-01T00:00:00Z',
      });

      expect(account!.id, 7);
    });

    test('without an id the account is unknown', () {
      expect(
        RommAccount.fromJson({'created_at': '2026-01-01T00:00:00Z'}),
        isNull,
      );
      expect(RommAccount.fromJson({'username': 'testuser'}), isNull);
    });

    test('without a readable creation time only the id is known', () {
      final account = RommAccount.fromJson({'id': 1, 'created_at': 'soon'});

      expect(account!.id, 1);
      expect(account.createdAt, isNull);
    });
  });

  group('scope', () {
    test('the same account gives the same scope in either time form', () {
      final five = RommAccount.fromJson({
        'id': 1,
        'created_at': '2026-12-01T00:13:28.731+00:00',
      });
      final four = RommAccount.fromJson({
        'id': 1,
        'created_at': '2026-12-01T00:13:28',
      });

      expect(five!.scope, four!.scope);
    });

    test('another account on the server gives another scope', () {
      final a = RommAccount.fromJson({
        'id': 1,
        'created_at': '2026-12-01T00:13:28Z',
      });
      final b = RommAccount.fromJson({
        'id': 2,
        'created_at': '2026-12-01T00:13:28Z',
      });

      expect(a!.scope, isNot(b!.scope));
    });

    test('a rebuilt server\'s first admin gives another scope', () {
      final before = RommAccount.fromJson({
        'id': 1,
        'created_at': '2025-03-01T10:00:00Z',
      });
      final rebuilt = RommAccount.fromJson({
        'id': 1,
        'created_at': '2026-12-01T09:00:00Z',
      });

      expect(before!.scope, isNot(rebuilt!.scope));
    });

    test('an account with no creation time is scoped by its id alone', () {
      final account = RommAccount.fromJson({'id': 4});

      expect(account!.scope, isNotEmpty);
      expect(
        account.scope,
        isNot(
          RommAccount.fromJson({'id': 4, 'created_at': '2026-01-01T00:00:00Z'})!
              .scope,
        ),
      );
    });
  });
  group('sameAccount', () {
    // 2026-12-01T00:13:28Z
    const utc = 'romm-account:1@1796084008';

    test('the same scope is the same account', () {
      expect(RommAccount.sameAccount(utc, utc), isTrue);
    });

    test('a time read as UTC that was local time is the same account', () {
      // A RomM 4 container with TZ=America/New_York stored 19:13:28 the day
      // before, without saying so; RomM 5 sends the instant in UTC.
      const local = 'romm-account:1@1796066008';
      // Nepal is UTC+5:45: a quarter-hour step, not a whole hour.
      const nepal = 'romm-account:1@1796104708';

      expect(RommAccount.sameAccount(utc, local), isTrue);
      expect(RommAccount.sameAccount(nepal, utc), isTrue);
    });

    test('a time on only one side is the same account', () {
      expect(RommAccount.sameAccount(utc, 'romm-account:1'), isTrue);
      expect(RommAccount.sameAccount('romm-account:1', utc), isTrue);
    });

    test('another id is another account', () {
      expect(
        RommAccount.sameAccount(utc, 'romm-account:2@1796084008'),
        isFalse,
      );
      expect(
        RommAccount.sameAccount('romm-account:1', 'romm-account:2'),
        isFalse,
      );
    });

    test('a rebuilt server\'s account is another account', () {
      // Seconds apart that are no whole number of quarter hours.
      expect(
        RommAccount.sameAccount(utc, 'romm-account:1@1796084017'),
        isFalse,
      );
      // A whole number of quarter hours, but more than any time zone.
      expect(
        RommAccount.sameAccount(
          utc,
          'romm-account:1@${1796084008 + 15 * 3600}',
        ),
        isFalse,
      );
      expect(
        RommAccount.sameAccount(utc, 'romm-account:1@${1796084008 - 86400}'),
        isFalse,
      );
    });

    test('a scope it cannot read is another account', () {
      expect(RommAccount.sameAccount(utc, 'something else'), isFalse);
      expect(
        RommAccount.sameAccount('romm-account:x', 'romm-account:x'),
        isTrue,
      );
    });
  });
}
