import 'package:test/test.dart';
import 'package:path/path.dart' as p;
import 'package:neostation/utils/safe_path.dart';

void main() {
  group('safeJoin (POSIX)', () {
    final ctx = p.posix;
    const root = '/data/saves';

    for (final name in [
      '../evil',
      '../../etc/passwd',
      'sub/../../evil',
      'sub/../file.srm', // stays inside, but `..` is never needed
      '/etc/passwd',
      '..',
      '.',
      '',
      '/',
      '..\\..\\evil',
      '\\evil',
      '\\\\server\\share\\x',
      'C:/Windows/x',
      'c:evil',
    ]) {
      test('refuses "$name"', () {
        expect(safeJoin(root, name, context: ctx), isNull);
      });
    }

    for (final (name, expected) in [
      ('game.srm', '/data/saves/game.srm'),
      ('mGBA/Pokemon Emerald.srm', '/data/saves/mGBA/Pokemon Emerald.srm'),
      (
        'eden/A Short Hike/ExtraData1/file.dat',
        '/data/saves/eden/A Short Hike/ExtraData1/file.dat',
      ),
      ('./game.srm', '/data/saves/game.srm'),
      ('sub//game.srm', '/data/saves/sub/game.srm'),
      ('a..b.srm', '/data/saves/a..b.srm'),
      ('...', '/data/saves/...'),
      ('Monsters, Inc./Disc 1.chd', '/data/saves/Monsters, Inc./Disc 1.chd'),
      ('ポケモン.sav', '/data/saves/ポケモン.sav'),
      (
        '%2e%2e/evil',
        '/data/saves/%2e%2e/evil',
      ), // never decoded: a literal name
      ('sub\\game.srm', '/data/saves/sub/game.srm'),
    ]) {
      test('keeps "$name" inside the root', () {
        expect(safeJoin(root, name, context: ctx), expected);
      });
    }
  });

  group('safeJoin (Windows)', () {
    final ctx = p.windows;
    const root = r'C:\Users\me\saves';

    for (final name in [
      r'..\evil.dll',
      r'..\..\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\x.bat',
      'C:/Windows/x',
      r'C:\Windows\x',
      r'D:x',
      r'\Windows\x',
      r'\\server\share\x',
      '../evil.dll',
    ]) {
      test('refuses "$name"', () {
        expect(safeJoin(root, name, context: ctx), isNull);
      });
    }

    test('keeps a nested name inside the root', () {
      expect(
        safeJoin(root, 'gba/Pokemon.srm', context: ctx),
        r'C:\Users\me\saves\gba\Pokemon.srm',
      );
      expect(
        safeJoin(root, r'gba\Pokemon.srm', context: ctx),
        r'C:\Users\me\saves\gba\Pokemon.srm',
      );
    });
  });

  group('safeJoin checks every part of the path', () {
    test('a control character anywhere is refused', () {
      expect(safeJoin('/data/saves', 'sub/a\u0000b.srm'), isNull);
      expect(safeJoin('/data/saves', 'a\u0001/b.srm'), isNull);
    });

    for (final name in [
      'sub/Game.srm:x',
      'NUL/x.srm',
      'aux.ps2/x.srm',
      'sub/COM1.srm',
      'PROGRA~1/x.srm',
      'dir./game.srm',
      'dir /game.srm',
      'sub/game.srm.',
    ]) {
      test('refuses "$name" on Windows, keeps it on POSIX', () {
        expect(safeJoin(r'C:\saves', name, context: p.windows), isNull);
        expect(safeJoin('/data/saves', name, context: p.posix), isNotNull);
      });
    }

    test('a part with a colon after the first is fine on POSIX', () {
      expect(
        safeJoin('/data/roms', 'PS2/R: Racing Evolution.iso', context: p.posix),
        '/data/roms/PS2/R: Racing Evolution.iso',
      );
      expect(
        safeJoin(r'C:\roms', 'PS2/R: Racing Evolution.iso', context: p.windows),
        isNull,
      );
    });
  });

  group('isSafeFileName on every platform', () {
    for (final ctx in [p.posix, p.windows]) {
      final style = ctx.style.name;
      for (final name in [
        'game.srm',
        'Pokemon Emerald (USA).gba',
        'a..b',
        '.hidden',
        'Console.srm',
        'COM10.srm',
        'Nullify.sav',
        'CON-Game.srm',
        'Ranma ~1~.sfc',
        'ポケモン.sav',
      ]) {
        test('accepts "$name" ($style)', () {
          expect(isSafeFileName(name, context: ctx), isTrue);
        });
      }
      for (final name in [
        '',
        '.',
        '..',
        'a/b',
        r'a\b',
        '../x',
        'C:x',
        'Q: Quest.srm',
        '/x',
      ]) {
        test('refuses "$name" ($style)', () {
          expect(isSafeFileName(name, context: ctx), isFalse);
        });
      }
      for (final (label, name) in [
        ('a NUL', 'Game.srm\u0000x'),
        ('a start-of-heading character', '\u0001'),
        ('a tab', 'Game\t.srm'),
        ('a newline', 'Game\n.srm'),
        ('a unit separator', 'Game\u001F.srm'),
        ('DEL', 'Game\u007F.srm'),
      ]) {
        test('refuses a name with $label ($style)', () {
          expect(isSafeFileName(name, context: ctx), isFalse);
        });
      }
    }
  });

  group('isSafeFileName on Windows only', () {
    for (final name in [
      'Game.srm:x',
      'Game.srm.',
      'Game.srm ',
      ' ',
      '...',
      'Monsters, Inc.',
      'ab:c',
      'Zelda: Link\'s Awakening.gb',
      'CON',
      'con',
      'PRN.txt',
      'AUX.ps2',
      'aux',
      'NUL.tar.gz',
      'CON .txt',
      'COM0',
      'COM1.srm',
      'com9.sav',
      'LPT0.x',
      'LPT9',
      'COM¹.x',
      'LPT³',
      r'CONIN$',
      r'conout$.log',
      'GAMESA~1.SRM',
      'PROGRA~1',
      'a~123456.b',
      'A~BC~1.TXT',
      'COM²',
      'LPT¹.srm',
      'CONıN\$',
      ' CON.txt',
      'a<b',
      'a>b',
      'a"b',
      'a|b',
      'a?b',
      'a*b',
    ]) {
      test('refuses "$name" on Windows, accepts it on POSIX', () {
        expect(isSafeFileName(name, context: p.windows), isFalse);
        expect(isSafeFileName(name, context: p.posix), isTrue);
      });
    }

    for (final name in [
      'COM10',
      'LPT10.srm',
      'CONSOLE',
      'AUXILIARY.ps2',
      'GAME~1 SAVE.SRM',
      'LONGERNA~1.SRM',
      'GAMESA~0.SRM',
      'GAMESA~1.SRMX',
      '.CON',
      'abcdef~123456.x',
      '~1',
    ]) {
      test('accepts "$name" on Windows', () {
        expect(isSafeFileName(name, context: p.windows), isTrue);
      });
    }
  });
}
