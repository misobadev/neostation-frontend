import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/save_path_key.dart';

// NEO-318: today one save file can hold two sync records, one under the path
// as it was listed and one under its normalised form. The new record finds a
// file by one key, the same for every spelling of that file on the platform.
void main() {
  String key(String path, SavePathPlatform platform) =>
      savePathKey(path, platform: platform);

  group('on Linux', () {
    const linux = SavePathPlatform.linux;

    test('resolves . and .., repeated and trailing separators', () {
      expect(
        key('/home/deck//Emulation/./saves/../saves/snes/', linux),
        '/home/deck/Emulation/saves/snes',
      );
      expect(key('//home/deck/a.srm', linux), '/home/deck/a.srm');
      expect(key('/', linux), '/');
    });

    test('keeps letter case: two spellings are two files', () {
      expect(
        key('/home/deck/Saves/Mario.srm', linux),
        isNot(key('/home/deck/saves/mario.srm', linux)),
      );
      expect(
        key('/home/deck/Saves/Mario.srm', linux),
        '/home/deck/Saves/Mario.srm',
      );
    });

    test('a backslash is part of a file name, not a separator', () {
      expect(key(r'/home/deck/a\b.srm', linux), r'/home/deck/a\b.srm');
    });

    test('the Android aliases mean nothing here', () {
      expect(key('/sdcard/saves/a.srm', linux), '/sdcard/saves/a.srm');
    });
  });

  group('on macOS', () {
    const macos = SavePathPlatform.macos;

    test('ignores letter case', () {
      expect(
        key('/Users/Me/Saves/Mario.srm', macos),
        key('/users/me/saves/mario.srm', macos),
      );
    });

    test('normalises like any POSIX path', () {
      expect(
        key('/Users/me//Saves/./x/../Mario.srm', macos),
        key('/users/me/saves/mario.srm', macos),
      );
    });
  });

  group('on Windows', () {
    const windows = SavePathPlatform.windows;

    test('forward and back slashes are the same, keyed with backslashes', () {
      final expected = key(r'C:\Games\Saves\mario.srm', windows);
      expect(key('C:/Games/Saves/mario.srm', windows), expected);
      expect(key(r'C:\Games/Saves\mario.srm', windows), expected);
      expect(expected, r'c:\games\saves\mario.srm');
    });

    test('resolves . and .., repeated and trailing separators', () {
      expect(
        key(r'C:\Games\\Saves\.\x\..\snes\', windows),
        r'c:\games\saves\snes',
      );
      expect(key('C:/', windows), r'c:\');
      expect(key('C://Games', windows), r'c:\games');
    });

    test('ignores letter case, drive letter included', () {
      expect(
        key(r'c:\games\saves\MARIO.SRM', windows),
        key(r'C:\Games\Saves\mario.srm', windows),
      );
      expect(key(r'D:\a.srm', windows), key(r'd:\a.srm', windows));
      expect(key(r'D:\a.srm', windows), isNot(key(r'C:\a.srm', windows)));
    });

    test('keeps a network share written with either slash', () {
      expect(key('//NAS/Saves/snes/a.srm', windows), r'\\nas\saves\snes\a.srm');
      expect(
        key(r'\\NAS\Saves/snes\a.srm', windows),
        r'\\nas\saves\snes\a.srm',
      );
    });

    test('the Android aliases mean nothing here', () {
      expect(key('/sdcard/a.srm', windows), r'\sdcard\a.srm');
    });

    test('an extended-length path is taken literally, but for letter case', () {
      // Windows resolves neither . nor .. after \\?\, nor turns slashes.
      expect(
        key(r'\\?\C:\Saves\..\Snes\.\A.srm', windows),
        r'\\?\c:\saves\..\snes\.\a.srm',
      );
      expect(key(r'\\?\C:\Saves//A.srm\', windows), r'\\?\c:\saves//a.srm\');
      expect(
        key(r'\\?\C:\Saves\A.srm', windows),
        key(r'\\?\c:\saves\a.srm', windows),
      );
    });
  });

  group('on Android', () {
    const android = SavePathPlatform.android;
    const thor = '/storage/emulated/0/RetroArch/saves/snes/Mario.srm';
    final thorKey = thor.toLowerCase();

    test('the spelling recorded on an AYN Thor keys in lower case', () {
      expect(
        key(thor, android),
        '/storage/emulated/0/retroarch/saves/snes/mario.srm',
      );
    });

    test('ignores letter case under /storage, as primary storage and SD '
        'cards do', () {
      // Checked on an AYN Thor (Android 13): the FUSE-backed primary storage,
      // its Android/data included, and an exFAT SD card both find a folder
      // whatever its letter case.
      expect(
        key(
          '/storage/emulated/0/ANDROID/DATA/COM.RETROARCH.AARCH64/FILES',
          android,
        ),
        key(
          '/storage/emulated/0/Android/data/com.retroarch.aarch64/files',
          android,
        ),
      );
      expect(
        key('/storage/emulated/0/RETROARCH/SAVES/x.srm', android),
        key('/storage/emulated/0/RetroArch/saves/X.srm', android),
      );
      expect(
        key('/storage/3734-3464/Beetle PCE/a.srm', android),
        key('/storage/3734-3464/BEETLE PCE/A.SRM', android),
      );
    });

    for (final alias in [
      '/sdcard',
      '/mnt/sdcard',
      '/storage/self/primary',
      '/mnt/user/0/emulated/0',
    ]) {
      test('$alias is primary shared storage', () {
        expect(key('$alias/RetroArch/saves/snes/Mario.srm', android), thorKey);
        expect(key(alias, android), '/storage/emulated/0');
        expect(key('$alias/', android), '/storage/emulated/0');
      });
    }

    test('an alias is matched whole, not as the start of a folder name', () {
      expect(key('/sdcard2/a.srm', android), '/sdcard2/a.srm');
      expect(
        key('/storage/self/primaryX/a.srm', android),
        '/storage/self/primaryx/a.srm',
      );
    });

    test('an alias reached through .. or a doubled separator still maps', () {
      expect(
        key('//sdcard//RetroArch/./saves/snes/../snes/Mario.srm', android),
        thorKey,
      );
      expect(
        key('/storage/../sdcard/RetroArch/saves/snes/Mario.srm', android),
        thorKey,
      );
    });

    test('keeps letter case outside /storage', () {
      // /data is ext4 or f2fs, where letter case tells files apart.
      const private = '/data/data/com.retroarch/RetroArch/Saves/A.srm';
      expect(key(private, android), private);
      expect(key(private, android), isNot(key(private.toLowerCase(), android)));
      expect(
        key('/Storage/emulated/0/A.srm', android),
        '/Storage/emulated/0/A.srm',
        reason: 'the root is case-sensitive',
      );
    });

    test('matches an alias whatever its letter case', () {
      expect(key('/SDCard/RetroArch/saves/snes/Mario.srm', android), thorKey);
      expect(key('/MNT/SDCARD', android), '/storage/emulated/0');
      expect(
        key('/Storage/Self/Primary/X.srm', android),
        '/storage/emulated/0/x.srm',
      );
    });

    test('an SD card stays on its own volume', () {
      expect(
        key('/storage/1A2B-3C4D/RetroArch/saves/Mario.srm', android),
        '/storage/1a2b-3c4d/retroarch/saves/mario.srm',
      );
    });
  });

  group('letter case', () {
    const folding = [
      SavePathPlatform.windows,
      SavePathPlatform.macos,
      SavePathPlatform.android,
    ];
    String root(SavePathPlatform platform) => switch (platform) {
      SavePathPlatform.windows => r'C:\Saves\',
      SavePathPlatform.android => '/storage/emulated/0/Saves/',
      _ => '/saves/',
    };

    test('only A to Z are folded; other letters keep their case', () {
      for (final platform in folding) {
        // Folding these the way Dart's toLowerCase does would give one key to
        // two files the file systems keep apart.
        for (final (upper, lower) in [
          ('\u212A', 'k'), // KELVIN SIGN: Dart lowers it to k
          ('\u1E9E', '\u00DF'), // CAPITAL SHARP S and ß
          ('\u0130', 'i\u0307'), // I WITH DOT ABOVE: Dart lowers it to i̇
          ('\u00C9', '\u00E9'), // É and é
        ]) {
          final a = key('${root(platform)}${upper}x.srm', platform);
          final b = key('${root(platform)}${lower}x.srm', platform);
          expect(a, isNot(b), reason: '$platform: $upper');
          expect(a, contains(upper), reason: '$platform: $upper');
        }
        expect(
          key('${root(platform)}\u212Ax.srm', platform),
          isNot(key('${root(platform)}Kx.srm', platform)),
          reason: '$platform: Kelvin against K',
        );
        expect(
          key('${root(platform)}\u0130x.srm', platform),
          isNot(key('${root(platform)}ix.srm', platform)),
          reason: '$platform: İ against i',
        );
      }
    });

    test('is kept on Linux', () {
      expect(key('/Saves/A.srm', SavePathPlatform.linux), '/Saves/A.srm');
    });
  });

  group('a relative path', () {
    test('is keyed as given, never made absolute', () {
      expect(key('saves/./a/../B.srm', SavePathPlatform.linux), 'saves/B.srm');
      expect(key(r'C:Saves\B.srm', SavePathPlatform.windows), r'c:saves\b.srm');
    });
  });

  group('on every platform', () {
    test('a SAF content URI is returned unchanged', () {
      const uri =
          'content://com.android.externalstorage.documents/tree/'
          'primary%3ARetroArch/document/primary%3ARetroArch%2Fsaves%2FA.srm';
      for (final platform in SavePathPlatform.values) {
        expect(key(uri, platform), uri, reason: platform.name);
      }
      expect(
        key('file:///home/deck/A.srm', SavePathPlatform.macos),
        'file:///home/deck/A.srm',
      );
    });

    test('an empty path stays empty', () {
      for (final platform in SavePathPlatform.values) {
        expect(key('', platform), '', reason: platform.name);
      }
    });

    test('a key is its own key', () {
      const samples = [
        '/home/deck//Saves/./a/../Mario.srm/',
        '/sdcard/RetroArch/saves/Mario.srm',
        '/SDCard/RetroArch/saves/Mario.srm',
        '/Storage/Self/Primary/x.srm',
        '/storage/Self/Primary/x.srm',
        '/data/data/com.retroarch/Saves/../A.srm',
        '/Storage/emulated/0/A.srm',
        '/storage/self/primary',
        '/mnt/user/0/emulated/0/x/',
        '/storage/1A2B-3C4D/x.srm',
        r'C:\Games/Saves\\..\MARIO.SRM',
        '//NAS/Saves/a.srm',
        r'\\?\C:\Saves\a.srm',
        r'\\?\C:\Saves\..\.\A.srm',
        'relative/./path/../x.srm',
        'content://x/y%2Fz',
        '',
      ];
      for (final platform in SavePathPlatform.values) {
        for (final sample in samples) {
          final once = key(sample, platform);
          expect(key(once, platform), once, reason: '$platform: $sample');
        }
      }
    });

    test('defaults to the running platform', () {
      const path = '/home/deck/Saves/Mario.srm';
      expect(savePathKey(path), key(path, SavePathPlatform.current));
    });
  });
  // NEO-319: the sync record's copy merges two spellings only when they are
  // surely one file. With letter case kept, a key differs only where the
  // spelling differs (separators, `.`/`..`, an Android alias), never in a
  // letter.
  group('under a folder', () {
    test('its keys start with the folder\'s and one separator', () {
      for (final (platform, folder, prefix) in [
        (SavePathPlatform.linux, '/home/deck/Saves/', '/home/deck/Saves/'),
        (SavePathPlatform.linux, r'/saves\', r'/saves\/'),
        (SavePathPlatform.linux, '/', '/'),
        (SavePathPlatform.macos, '/Users/deck/Saves', '/users/deck/saves/'),
        (SavePathPlatform.windows, 'C:/Saves', r'c:\saves\'),
        (SavePathPlatform.windows, r'C:\', r'c:\'),
        (SavePathPlatform.windows, r'\\?\C:\Saves', r'\\?\c:\saves\'),
        (SavePathPlatform.android, '/sdcard', '/storage/emulated/0/'),
      ]) {
        expect(savePathKeyPrefix(folder, platform: platform), prefix);
      }
      expect(savePathKeyPrefix(''), isNull);
    });

    test('the part inside keeps its letter case, however the folder is '
        'spelt', () {
      for (final (platform, folder, path, inside) in [
        (
          SavePathPlatform.android,
          '/storage/emulated/0/RetroArch/saves',
          '/sdcard/retroarch/SAVES/FCEUmm/Zelda.srm',
          'FCEUmm/Zelda.srm',
        ),
        (
          SavePathPlatform.windows,
          'c:/saves',
          r'C:\Saves\FCEUmm\Zelda.srm',
          r'FCEUmm\Zelda.srm',
        ),
        (SavePathPlatform.linux, '/', '/Zelda.srm', 'Zelda.srm'),
        (SavePathPlatform.linux, '/saves', '/saves2/Zelda.srm', null),
        (SavePathPlatform.linux, '/saves', '/Saves/Zelda.srm', null),
        (SavePathPlatform.linux, '/saves', '/saves', null),
        (SavePathPlatform.linux, '', '/saves/Zelda.srm', null),
      ]) {
        expect(
          savePathInside(folder, path, platform: platform),
          inside,
          reason: '$path in $folder',
        );
      }
    });
  });

  group('with letter case kept', () {
    String kept(String path, SavePathPlatform platform) =>
        savePathKey(path, platform: platform, foldCase: false);

    test('keeps letter case where the key folds it', () {
      expect(
        kept(
          '/storage/emulated/0/RetroArch/Saves/Mario.srm',
          SavePathPlatform.android,
        ),
        '/storage/emulated/0/RetroArch/Saves/Mario.srm',
      );
      expect(
        kept('/Users/deck/Saves/Mario.srm', SavePathPlatform.macos),
        '/Users/deck/Saves/Mario.srm',
      );
      expect(
        kept(r'C:\Games\Saves\MARIO.SRM', SavePathPlatform.windows),
        r'c:\Games\Saves\MARIO.SRM',
      );
      expect(
        kept(r'\\?\C:\Saves\A.srm', SavePathPlatform.windows),
        r'\\?\c:\Saves\A.srm',
      );
    });

    test('two spellings of a letter are two keys', () {
      expect(
        kept('/storage/emulated/0/Saves/Mario.srm', SavePathPlatform.android),
        isNot(
          kept('/storage/emulated/0/saves/mario.srm', SavePathPlatform.android),
        ),
      );
    });

    test('a Windows drive letter is one whatever its letter case', () {
      const windows = SavePathPlatform.windows;
      expect(
        kept(r'C:\Saves\Mario.srm', windows),
        kept(r'c:\Saves\Mario.srm', windows),
      );
      expect(
        kept(r'C:\Saves\Mario.srm', windows),
        isNot(kept(r'C:\saves\Mario.srm', windows)),
        reason: 'only the drive letter',
      );
      expect(
        kept(r'\\?\C:\Saves\Mario.srm', windows),
        kept(r'\\?\c:\Saves\Mario.srm', windows),
        reason: 'an extended-length path too',
      );
      expect(
        kept('/C:/Saves/Mario.srm', SavePathPlatform.linux),
        '/C:/Saves/Mario.srm',
        reason: 'only on Windows',
      );
    });

    test('still resolves separators, . and ..', () {
      expect(
        kept('/Users/deck//Saves/./A/../Mario.srm/', SavePathPlatform.macos),
        '/Users/deck/Saves/Mario.srm',
      );
      expect(
        kept('C:/Games/Saves/../Saves/Mario.SRM', SavePathPlatform.windows),
        r'c:\Games\Saves\Mario.SRM',
      );
    });

    test('still maps an Android alias, whatever its letter case', () {
      const android = SavePathPlatform.android;
      expect(
        kept('/sdcard/Saves/Mario.srm', android),
        '/storage/emulated/0/Saves/Mario.srm',
      );
      expect(
        kept('/SDCard/Saves/Mario.srm', android),
        '/storage/emulated/0/Saves/Mario.srm',
      );
      expect(
        kept('/storage/self/primary/Saves/Mario.srm', android),
        kept('/storage/emulated/0/Saves/Mario.srm', android),
      );
    });

    test('is what the key folds: folding it gives the key', () {
      const samples = [
        '/sdcard/RetroArch/Saves/Mario.srm',
        '/Storage/Self/Primary/x.SRM',
        '/Users/deck/Saves/../Mario.srm',
        r'C:\Games/Saves\\..\MARIO.SRM',
        r'\\?\C:\Saves\..\.\A.srm',
        '/data/data/com.retroarch/Saves/A.srm',
      ];
      for (final platform in SavePathPlatform.values) {
        for (final sample in samples) {
          expect(
            key(kept(sample, platform), platform),
            key(sample, platform),
            reason: '$platform: $sample',
          );
        }
      }
    });

    test('a kept key is its own kept key', () {
      for (final platform in SavePathPlatform.values) {
        const sample = '/sdcard//Saves/./Mario.srm';
        final once = kept(sample, platform);
        expect(kept(once, platform), once, reason: platform.name);
      }
    });

    test('folding stays the default', () {
      expect(
        savePathKey('/Users/deck/Mario.srm', platform: SavePathPlatform.macos),
        '/users/deck/mario.srm',
      );
    });
  });
}
