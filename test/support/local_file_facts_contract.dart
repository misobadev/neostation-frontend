import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/sync/retroarch_state_signature.dart';

/// The user the file facts under test run as: `/media/<user>` and
/// `/run/media/<user>` hold their volumes.
const String contractUser = 'deck';

/// What the contract suite needs from the file facts under test.
abstract class LocalFileFactsHarness {
  /// The facts, running as [contractUser].
  LocalFileFacts get facts;

  /// Where the POSIX path [path] of a system's layout (`/storage/…`,
  /// `/media/…`) lives for these facts.
  String sys(String path);

  Future<void> makeFolder(String folder);

  /// Takes [folder] away with everything in it: unmounts it, for a volume.
  Future<void> removeFolder(String folder);

  Future<void> write(String path, List<int> bytes);

  /// Writes [bytes] at [path] keeping its time.
  Future<void> writeKeepingTime(String path, List<int> bytes);

  /// Gives the file at [path] a new time, its bytes kept.
  Future<void> touch(String path);

  /// Puts a link at [path] to [target].
  Future<void> link(String path, String target);

  /// Makes [path] unreadable; false when this platform or user can't.
  Future<bool> makeUnreadable(String path);

  /// Runs [action] once, between the next settle check's two reads.
  set duringNextSettle(Future<void> Function() action);
}

/// The behaviour every [LocalFileFacts] must show, run against the harness
/// [makeHarness] builds afresh for each test.
///
/// The layout: a card mounted at `/storage/1234-ABCD`, the primary storage
/// at `/storage/emulated/0`, the user's folder `/media/deck`, and `/run`
/// with no `/run/media` in it.
void localFileFactsContract(
  String name,
  Future<LocalFileFactsHarness> Function() makeHarness, {
  Future<void> Function()? tearDownHarness,
}) {
  group('$name honours the local file facts contract:', () {
    late LocalFileFactsHarness h;
    late LocalFileFacts facts;

    /// A path on the mounted card.
    String card(String relative) => h.sys('/storage/1234-ABCD/$relative');

    setUp(() async {
      h = await makeHarness();
      facts = h.facts;
      for (final folder in [
        '/storage/1234-ABCD',
        '/storage/emulated/0',
        '/media/$contractUser',
        '/run',
      ]) {
        await h.makeFolder(h.sys(folder));
      }
    });

    if (tearDownHarness != null) tearDown(tearDownHarness);

    String md5Of(List<int> bytes) => crypto.md5.convert(bytes).toString();

    group('presence', () {
      test('a file is present, and not a link', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        final presence = await facts.presence(save);
        expect((presence as FilePresent).isLink, isFalse);
      });

      test('a missing file in a folder that is there is absent', () async {
        expect(await facts.presence(card('Zelda.srm')), isA<FileAbsent>());
      });

      test('a missing folder on a volume that is there makes its files '
          'absent', () async {
        expect(
          await facts.presence(card('saves/snes/Zelda.srm')),
          isA<FileAbsent>(),
        );
      });

      test('a file on a card that is not mounted is unknown', () async {
        final save = h.sys('/storage/5555-AAAA/Zelda.srm');
        expect(await facts.presence(save), isA<FileUnknown>());
        expect(await facts.md5(save), isA<FileHashUnreadable>());
        expect(await facts.check(save), isA<FileCheckUnreadable>());
        expect(await facts.settled(save), isA<FileSettleUnreadable>());
        expect(await facts.stateCore(save), isNull);
      });

      test('a card taken away makes what was on it unknown', () async {
        await h.write(card('saves/Zelda.srm'), [1]);
        await h.removeFolder(h.sys('/storage/1234-ABCD'));
        expect(
          await facts.presence(card('saves/Zelda.srm')),
          isA<FileUnknown>(),
        );
        expect((await facts.scan(card('saves'))).complete, isFalse);
      });

      test('a missing folder that holds volumes is unknown: the walk never '
          'climbs past it', () async {
        // `/run` is there; `/run/media` is not.
        for (final path in [
          '/run/media/Zelda.srm',
          '/run/media/$contractUser/CARD/saves/Zelda.srm',
        ]) {
          expect(
            await facts.presence(h.sys(path)),
            isA<FileUnknown>(),
            reason: path,
          );
        }
      });

      test('a volume mounted by its label right under /media is a volume: a '
          'missing folder on it is absent', () async {
        await h.makeFolder(h.sys('/media/SAVES'));
        expect(
          await facts.presence(h.sys('/media/SAVES/saves/Zelda.srm')),
          isA<FileAbsent>(),
        );
        expect(
          await facts.presence(h.sys('/media/SAVES/Zelda.srm')),
          isA<FileAbsent>(),
        );
        final scan = await facts.scan(h.sys('/media/SAVES/saves'));
        expect(scan.complete, isTrue);
      });

      test('a volume in the user\'s media folder: a missing folder on it is '
          'absent, the volume missing unknown', () async {
        await h.makeFolder(h.sys('/media/$contractUser/CARD'));
        expect(
          await facts.presence(
            h.sys('/media/$contractUser/CARD/saves/Zelda.srm'),
          ),
          isA<FileAbsent>(),
        );
        expect(
          await facts.presence(
            h.sys('/media/$contractUser/SAVES/saves/Zelda.srm'),
          ),
          isA<FileUnknown>(),
        );
      });

      test(
        'a link is present, as a link, even one that points nowhere',
        () async {
          final target = card('Zelda.srm');
          await h.write(target, [1]);
          final link = card('Link.srm');
          await h.link(link, target);
          expect(((await facts.presence(link)) as FilePresent).isLink, isTrue);

          final dangling = card('Dangling.srm');
          await h.link(dangling, card('Nowhere.srm'));
          expect(
            ((await facts.presence(dangling)) as FilePresent).isLink,
            isTrue,
          );
        },
      );

      test(
        'a folder where a save should be is unknown, and never read',
        () async {
          final save = card('Zelda.srm');
          await h.makeFolder(save);
          expect(await facts.presence(save), isA<FileUnknown>());
          expect(await facts.md5(save), isA<FileHashUnreadable>());
          expect(await facts.settled(save), isA<FileSettleUnreadable>());
          expect(await facts.stateCore(save), isNull);
        },
      );

      test('a URI is unknown', () async {
        const uri =
            'content://com.android.externalstorage.documents/tree/'
            'primary%3ASaves/document/primary%3ASaves%2FZelda.srm';
        expect(await facts.presence(uri), isA<FileUnknown>());
        expect(await facts.md5(uri), isA<FileHashUnreadable>());
        expect(await facts.check(uri), isA<FileCheckUnreadable>());
      });

      test(
        'a file in a folder that can\'t be read is unknown, never absent',
        () async {
          final folder = card('locked');
          final save = card('locked/Zelda.srm');
          await h.write(save, [1, 2, 3]);
          if (!await h.makeUnreadable(folder)) {
            markTestSkipped('This platform or user can read any folder');
            return;
          }
          expect(await facts.presence(save), isA<FileUnknown>());
          expect(
            await facts.presence(card('locked/Other.srm')),
            isA<FileUnknown>(),
          );
          expect(await facts.md5(save), isA<FileHashUnreadable>());
          expect(await facts.check(save), isA<FileCheckUnreadable>());
          expect(await facts.settled(save), isA<FileSettleUnreadable>());
          expect((await facts.scan(card(''))).complete, isFalse);
        },
      );
    });

    group('MD5', () {
      test('of a file, with its size and time', () async {
        final save = card('Zelda.srm');
        final bytes = List.generate(100000, (i) => i % 251);
        await h.write(save, bytes);
        final hash = await facts.md5(save);
        expect((hash as FileHashed).md5, md5Of(bytes));
        expect(hash.size, bytes.length);

        await h.touch(save);
        final touched = (await facts.md5(save)) as FileHashed;
        expect(touched.md5, hash.md5);
        expect(touched.fileTime, isNot(hash.fileTime));
      });

      test('of no file is absent, not unreadable', () async {
        expect(await facts.md5(card('Zelda.srm')), isA<FileHashAbsent>());
      });

      test('never through a link: a link is unreadable', () async {
        final target = card('Zelda.srm');
        await h.write(
          target,
          File('test/fixtures/fceumm_sample.state').readAsBytesSync(),
        );
        final link = card('Link.state');
        await h.link(link, target);
        expect(await facts.md5(link), isA<FileHashUnreadable>());
        expect(await facts.check(link), isA<FileCheckUnreadable>());
        expect(await facts.settled(link), isA<FileSettleUnreadable>());
        expect(await facts.stateCore(link), isNull);
        expect(await facts.stateCore(target), isNotNull);
      });
    });

    group('the file check', () {
      test('gives the size and time MD5 gives, and follows a change of '
          'either', () async {
        final save = card('Zelda.srm');
        final bytes = List.generate(100000, (i) => i % 251);
        await h.write(save, bytes);
        final hash = (await facts.md5(save)) as FileHashed;
        final checked = (await facts.check(save)) as FileChecked;
        expect(checked.size, hash.size);
        expect(checked.fileTime, hash.fileTime);

        await h.touch(save);
        final touched = (await facts.check(save)) as FileChecked;
        expect(touched.fileTime, isNot(checked.fileTime));
        expect(
          touched.fileTime,
          ((await facts.md5(save)) as FileHashed).fileTime,
        );

        await h.writeKeepingTime(save, [...bytes, 1]);
        final grown = (await facts.check(save)) as FileChecked;
        expect(grown.size, bytes.length + 1);
      });

      test('of a file it may not read is still its size and time', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        final before = (await facts.check(save)) as FileChecked;
        if (!await h.makeUnreadable(save)) {
          markTestSkipped('This platform or user can read any file');
          return;
        }
        final after = (await facts.check(save)) as FileChecked;
        expect(after.size, before.size);
        expect(after.fileTime, before.fileTime);
      });

      test('of no file is absent, not unreadable', () async {
        expect(await facts.check(card('Zelda.srm')), isA<FileCheckAbsent>());
      });

      test('of a folder where a save should be is unreadable', () async {
        final folder = card('Zelda.srm');
        await h.makeFolder(folder);
        expect(await facts.check(folder), isA<FileCheckUnreadable>());
      });
    });

    group('settling', () {
      test('a file left alone is settled, with its hash and time', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        final settle = await facts.settled(save);
        expect((settle as FileSettled).md5, md5Of([1, 2, 3]));
        expect(settle.size, 3);
        expect(
          settle.fileTime,
          ((await facts.md5(save)) as FileHashed).fileTime,
        );
      });

      test('a file whose bytes change at the same size and time while it '
          'waits is still being written', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        h.duringNextSettle = () => h.writeKeepingTime(save, [9, 9, 9]);
        expect(await facts.settled(save), isA<FileStillWriting>());
      });

      test('a file that grows while it waits is still being written', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        h.duringNextSettle = () => h.write(save, [1, 2, 3, 4]);
        expect(await facts.settled(save), isA<FileStillWriting>());
      });

      test('a file written again with the same bytes while it waits is still '
          'being written', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        h.duringNextSettle = () => h.touch(save);
        expect(await facts.settled(save), isA<FileStillWriting>());
      });

      test('an empty file never settles', () async {
        final save = card('Zelda.srm');
        await h.write(save, []);
        expect(await facts.settled(save), isA<FileStillWriting>());
      });

      test('no file is absent', () async {
        expect(await facts.settled(card('Zelda.srm')), isA<FileSettleAbsent>());
      });
    });

    group('the core of a state', () {
      for (final fixture in ['fceumm_sample.state', 'mesen_sample.state']) {
        test(
          '$fixture: read from the head, the same as from the whole file',
          () async {
            final bytes = [
              ...File('test/fixtures/$fixture').readAsBytesSync(),
              // Long enough that the head is only part of it.
              ...List.filled(64 * 1024, 7),
            ];
            final state = card('Zelda.state');
            await h.write(state, bytes);
            final whole = RetroArchStateSignature.token(bytes);
            expect(whole, isNotNull);
            expect(await facts.stateCore(state), whole);
          },
        );
      }

      test('the two fixtures name different cores', () async {
        final a = card('a.state');
        final b = card('b.state');
        await h.write(
          a,
          File('test/fixtures/fceumm_sample.state').readAsBytesSync(),
        );
        await h.write(
          b,
          File('test/fixtures/mesen_sample.state').readAsBytesSync(),
        );
        expect(await facts.stateCore(a), isNot(await facts.stateCore(b)));
      });

      test('a file that is no state, and no file, give no opinion', () async {
        final save = card('Zelda.srm');
        await h.write(save, List.filled(9000, 1));
        expect(await facts.stateCore(save), isNull);
        expect(await facts.stateCore(card('None.state')), isNull);
      });

      test('a state whose core comes after the head gives no opinion: only '
          'the head is read', () async {
        // A plain container whose first block runs past the head, so its
        // MEM block is only found by reading on.
        final filler = RetroArchStateSignature.headLength + 100;
        final bytes = [
          ...'RASTATE'.codeUnits,
          1,
          ...'ACHV'.codeUnits,
          ..._u32(filler),
          ...List.filled(filler, 0),
          ...'MEM '.codeUnits,
          ..._u32(8),
          ...'FCS\xff'.codeUnits,
          0,
          0,
          0,
          0,
        ];
        expect(RetroArchStateSignature.token(bytes), isNotNull);
        final state = card('Zelda.state');
        await h.write(state, bytes);
        expect(await facts.stateCore(state), isNull);
      });
    });

    group('scanning a folder', () {
      test('a file it may not read is listed, and the scan stays '
          'complete', () async {
        final save = card('Zelda.srm');
        await h.write(save, [1, 2, 3]);
        await h.write(card('Mario.srm'), [4]);
        if (!await h.makeUnreadable(save)) {
          markTestSkipped('This platform or user can read any file');
          return;
        }
        final scan = await facts.scan(card(''));
        expect(
          scan.files.map((f) => f.path.split('/').last),
          unorderedEquals(['Zelda.srm', 'Mario.srm']),
        );
        expect(scan.complete, isTrue);
      });

      test(
        'lists its files and links, subfolders included, and is complete',
        () async {
          await h.write(card('Zelda.srm'), [1]);
          await h.write(card('FCEUmm/Mario.srm'), [2]);
          await h.makeFolder(card('Empty'));
          await h.link(card('Link.srm'), card('Zelda.srm'));
          await h.link(card('Dangling.srm'), card('Nowhere.srm'));
          final scan = await facts.scan(card(''));
          expect(scan.complete, isTrue);
          expect(
            scan.files.map((f) => (f.path, f.isLink)),
            unorderedEquals([
              (card('Zelda.srm'), false),
              (card('FCEUmm/Mario.srm'), false),
              (card('Link.srm'), true),
              (card('Dangling.srm'), true),
            ]),
          );
          final top = await facts.scan(card(''), recursive: false);
          expect(
            top.files.map((f) => f.path),
            unorderedEquals([
              card('Zelda.srm'),
              card('Link.srm'),
              card('Dangling.srm'),
            ]),
          );
        },
      );

      test(
        'a link to a folder is not followed, so the scan is not complete',
        () async {
          final elsewhere = h.sys('/storage/emulated/0/elsewhere');
          await h.write(h.sys('/storage/emulated/0/elsewhere/Zelda.srm'), [1]);
          await h.link(card('saves/snes'), elsewhere);
          await h.write(card('saves/Mario.srm'), [2]);
          final scan = await facts.scan(card('saves'));
          expect(scan.complete, isFalse);
          expect(scan.files.map((f) => f.path), [card('saves/Mario.srm')]);
        },
      );

      test(
        'a missing folder on a volume that is there is complete and empty',
        () async {
          final scan = await facts.scan(card('saves'));
          expect(scan.complete, isTrue);
          expect(scan.files, isEmpty);
        },
      );

      test('a card that is not mounted is not complete', () async {
        for (final folder in [
          '/storage/5555-AAAA',
          '/storage/5555-AAAA/saves',
          '/media/$contractUser/SAVES',
          '/run/media/$contractUser/SAVES',
        ]) {
          final scan = await facts.scan(h.sys(folder));
          expect(scan.complete, isFalse, reason: folder);
          expect(scan.files, isEmpty, reason: folder);
        }
      });
    });
  });
}

List<int> _u32(int n) => [n & 0xff, (n >> 8) & 0xff, (n >> 16) & 0xff, n >> 24];
