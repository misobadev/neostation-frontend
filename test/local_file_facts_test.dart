import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:path/path.dart' as p;

import 'support/fake_local_file_facts.dart';
import 'support/local_file_facts_contract.dart';

/// The disk's facts over a temporary folder standing for `/`: a system's
/// layout is built inside it, and the default rule for where volumes are
/// mounted is applied to each folder's path within it.
class _IoHarness implements LocalFileFactsHarness {
  _IoHarness(this.tmp) {
    facts = IoLocalFileFacts(
      wait: (delay) async {
        waits.add(delay);
        final action = _during;
        _during = null;
        await action?.call();
      },
      isVolumeHolder: (folder) {
        if (!p.equals(folder, tmp.path) && !p.isWithin(tmp.path, folder)) {
          return false;
        }
        final inside = p.split(p.relative(folder, from: tmp.path));
        final posix = '/${inside.where((s) => s != '.').join('/')}';
        return isPosixVolumeHolder(posix, userName: contractUser);
      },
    );
  }

  final Directory tmp;
  final List<Duration> waits = [];
  final List<String> locked = [];
  Future<void> Function()? _during;

  @override
  late final IoLocalFileFacts facts;

  @override
  String sys(String path) =>
      p.joinAll([tmp.path, ...path.split('/').where((s) => s.isNotEmpty)]);

  @override
  Future<void> makeFolder(String folder) =>
      Directory(folder).create(recursive: true);

  @override
  Future<void> removeFolder(String folder) =>
      Directory(folder).delete(recursive: true);

  @override
  Future<void> write(String path, List<int> bytes) async {
    await Directory(p.dirname(path)).create(recursive: true);
    await File(path).writeAsBytes(bytes, flush: true);
  }

  @override
  Future<void> writeKeepingTime(String path, List<int> bytes) async {
    final file = File(path);
    final time = await file.lastModified();
    await file.writeAsBytes(bytes, flush: true);
    await file.setLastModified(time);
  }

  @override
  Future<void> touch(String path) async {
    final file = File(path);
    final time = await file.lastModified();
    await file.setLastModified(time.add(const Duration(seconds: 2)));
  }

  @override
  Future<void> link(String path, String target) async {
    await Directory(p.dirname(path)).create(recursive: true);
    await Link(path).create(target);
  }

  @override
  Future<bool> makeUnreadable(String path) async {
    if (Platform.isWindows) return false;
    await Process.run('chmod', ['000', path]);
    locked.add(path);
    try {
      await Directory(path).list().toList();
      // Root, say, reads it anyway.
      return false;
    } on FileSystemException {
      return true;
    }
  }

  @override
  set duringNextSettle(Future<void> Function() action) => _during = action;

  Future<void> tearDown() async {
    for (final path in locked) {
      await Process.run('chmod', ['755', path]);
    }
    if (await tmp.exists()) await tmp.delete(recursive: true);
  }
}

class _FakeHarness implements LocalFileFactsHarness {
  @override
  final FakeLocalFileFacts facts = FakeLocalFileFacts(userName: contractUser);

  @override
  String sys(String path) => p.posix.normalize(path);

  @override
  Future<void> makeFolder(String folder) async => facts.makeFolder(folder);

  @override
  Future<void> removeFolder(String folder) async => facts.removeFolder(folder);

  @override
  Future<void> write(String path, List<int> bytes) async =>
      facts.write(path, bytes);

  @override
  Future<void> writeKeepingTime(String path, List<int> bytes) async =>
      facts.writeKeepingTime(path, bytes);

  @override
  Future<void> touch(String path) async => facts.touch(path);

  @override
  Future<void> link(String path, String target) async =>
      facts.link(path, target);

  @override
  Future<bool> makeUnreadable(String path) async {
    facts.makeUnreadable(path);
    return true;
  }

  @override
  set duringNextSettle(Future<void> Function() action) =>
      facts.duringNextSettle = action;
}

void main() {
  _IoHarness? io;
  localFileFactsContract('The disk', () async {
    final tmp = await Directory.systemTemp.createTemp('local_file_facts');
    return io = _IoHarness(tmp);
  }, tearDownHarness: () async => io?.tearDown());

  localFileFactsContract('The fake', () async => _FakeHarness());

  group('The disk', () {
    late _IoHarness h;
    late String card;

    setUp(() async {
      h = _IoHarness(await Directory.systemTemp.createTemp('local_file_facts'));
      card = h.sys('/storage/1234-ABCD');
      await h.makeFolder(card);
    });

    tearDown(() => h.tearDown());

    test('waits two seconds between the reads by default', () async {
      expect(IoLocalFileFacts().settleDelay, const Duration(seconds: 2));
      final save = p.join(card, 'Zelda.srm');
      await h.write(save, [1]);
      await h.facts.settled(save);
      expect(h.waits, [const Duration(seconds: 2)]);
    });

    test('waits as long as it is set to', () async {
      final waits = <Duration>[];
      final facts = IoLocalFileFacts(
        settleDelay: const Duration(milliseconds: 300),
        wait: (delay) async => waits.add(delay),
      );
      final save = p.join(card, 'Zelda.srm');
      await h.write(save, [1]);
      expect(await facts.settled(save), isA<FileSettled>());
      expect(waits, [const Duration(milliseconds: 300)]);
    });

    test('a file where a folder should be makes the save unknown', () async {
      await h.write(p.join(card, 'saves'), [1]);
      expect(
        await h.facts.presence(p.join(card, 'saves', 'Zelda.srm')),
        isA<FileUnknown>(),
      );
    });

    test('a file the user may not read is present, but unreadable', () async {
      final save = p.join(card, 'Zelda.srm');
      await h.write(save, [1, 2, 3]);
      if (Platform.isWindows) {
        markTestSkipped('chmod is POSIX');
        return;
      }
      await Process.run('chmod', ['000', save]);
      addTearDown(() => Process.run('chmod', ['644', save]));
      if (await File(save)
          .readAsBytes()
          .then((_) => true, onError: (_) => false)) {
        markTestSkipped('This user reads any file');
        return;
      }
      expect(await h.facts.presence(save), isA<FilePresent>());
      expect(await h.facts.md5(save), isA<FileHashUnreadable>());
      // Its size and time need no permission to read.
      expect(await h.facts.check(save), isA<FileChecked>());
      expect(await h.facts.stateCore(save), isNull);
    });

    test('a pipe where a save should be is never read, nor listed', () async {
      if (Platform.isWindows) {
        markTestSkipped('mkfifo is POSIX');
        return;
      }
      final pipe = p.join(card, 'Zelda.srm');
      final made = await Process.run('mkfifo', [pipe]);
      if (made.exitCode != 0) {
        markTestSkipped('mkfifo is not available');
        return;
      }
      await h.write(p.join(card, 'Mario.srm'), [1]);
      // Reading a pipe with no writer waits for ever: these must not.
      expect(await h.facts.presence(pipe), isA<FileUnknown>());
      expect(await h.facts.md5(pipe), isA<FileHashUnreadable>());
      expect(await h.facts.check(pipe), isA<FileCheckUnreadable>());
      expect(await h.facts.settled(pipe), isA<FileSettleUnreadable>());
      expect(await h.facts.stateCore(pipe), isNull);
      final scan = await h.facts.scan(card);
      expect(scan.files.map((f) => p.basename(f.path)), ['Mario.srm']);
    }, timeout: const Timeout(Duration(seconds: 10)));

    test("the user's own folder under /media holds volumes, a lookalike "
        "doesn't", () {
      final user = Platform.environment['USER'];
      if (Platform.isWindows || user == null || user.isEmpty) {
        markTestSkipped('No user in the environment');
        return;
      }
      final holds = IoLocalFileFacts.defaultIsVolumeHolder(userName: user);
      expect(holds('/media/$user'), isTrue);
      expect(holds('/media/$user-not'), isFalse);
    });
  });

  group('Where volumes are mounted', () {
    for (final folder in [
      '/',
      '/storage',
      '/storage/emulated',
      '/mnt',
      '/mnt/media_rw',
      '/media',
      '/run/media',
      '/media/$contractUser',
      '/run/media/$contractUser',
      '/Volumes',
    ]) {
      test('$folder holds volumes', () {
        expect(isPosixVolumeHolder(folder, userName: contractUser), isTrue);
      });
    }

    for (final folder in [
      '/storage/emulated/0',
      '/storage/1234-ABCD',
      '/media/SAVES',
      '/run/media/SAVES',
      '/media/$contractUser/SDCARD',
      '/home/$contractUser',
    ]) {
      test('$folder does not', () {
        expect(isPosixVolumeHolder(folder, userName: contractUser), isFalse);
      });
    }

    test('with no user known, any folder straight under /media may hold '
        'volumes, and nothing deeper does', () {
      expect(isPosixVolumeHolder('/media/$contractUser'), isTrue);
      expect(isPosixVolumeHolder('/run/media/CARD'), isTrue);
      expect(isPosixVolumeHolder('/media/$contractUser/CARD'), isFalse);
      // With the user known, another folder there is a volume, not a holder.
      expect(
        isPosixVolumeHolder('/media/CARD', userName: contractUser),
        isFalse,
      );
    });

    test('on Windows there is none', () {
      final holds = IoLocalFileFacts.defaultIsVolumeHolder(
        userName: contractUser,
      );
      expect(holds('/storage'), !Platform.isWindows);
    });
  });

  test(
    "the fake can't tell what lies under a link, as the disk follows it",
    () async {
      final facts = FakeLocalFileFacts(userName: contractUser);
      facts.makeFolder('/home/$contractUser/real');
      facts.write('/home/$contractUser/real/Zelda.srm', [1]);
      facts.link('/home/$contractUser/saves', '/home/$contractUser/real');
      expect(
        await facts.presence('/home/$contractUser/saves/Zelda.srm'),
        isA<FileUnknown>(),
      );
    },
  );

  test('a link to a folder hides nothing from a scan one level deep', () async {
    final root = await Directory.systemTemp.createTemp('facts-scan');
    addTearDown(() => root.delete(recursive: true));
    final real = await Directory(p.join(root.path, 'real')).create();
    await File(p.join(real.path, 'Zelda.srm')).writeAsBytes([1]);
    final saves = await Directory(p.join(root.path, 'saves')).create();
    await File(p.join(saves.path, 'Mario.srm')).writeAsBytes([2]);
    await Link(p.join(saves.path, 'snes')).create(real.path);
    final facts = IoLocalFileFacts(userName: contractUser);

    final flat = await facts.scan(saves.path, recursive: false);
    expect(flat.complete, isTrue);
    expect(flat.files.map((f) => p.basename(f.path)), ['Mario.srm']);
    final deep = await facts.scan(saves.path, recursive: true);
    expect(deep.complete, isFalse);
  }, skip: Platform.isWindows ? 'links need rights on Windows' : false);

  group('Following links to folders', () {
    late Directory root;
    late String saves;
    late IoLocalFileFacts facts;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('facts-links');
      saves = p.join(root.path, 'saves');
      await Directory(saves).create();
      facts = IoLocalFileFacts(userName: contractUser, followFolderLinks: true);
    });

    tearDown(() async {
      await Process.run('chmod', ['-R', 'u+rwx', root.path]);
      await root.delete(recursive: true);
    });

    String at(String path) => p.joinAll([root.path, ...path.split('/')]);

    Future<void> write(String path) async {
      await Directory(p.dirname(at(path))).create(recursive: true);
      await File(at(path)).writeAsBytes([1]);
    }

    Future<void> link(String path, String target) =>
        Link(at(path)).create(at(target));

    /// What a scan of [folder] lists, relative to the root, links marked.
    Future<(List<String>, bool)> scan([
      String folder = 'saves',
      bool recursive = true,
    ]) async {
      final found = await facts.scan(at(folder), recursive: recursive);
      return (
        [
          for (final file in found.files)
            '${p.relative(file.path, from: root.path)}'
                '${file.isLink ? ' (link)' : ''}',
        ]..sort(),
        found.complete,
      );
    }

    void expectScan(
      (List<String>, bool) found,
      List<String> files,
      bool whole,
    ) {
      expect(found.$1, files);
      expect(found.$2, whole);
    }

    test('it is off unless asked for', () {
      expect(IoLocalFileFacts().followFolderLinks, isFalse);
    });

    test('a linked folder outside the root is listed by the path it was '
        'reached by, subfolders included', () async {
      await write('card/snes/Zelda.srm');
      await write('card/snes/core/Mario.srm');
      await write('saves/Metroid.srm');
      await link('saves/snes', 'card/snes');
      expectScan(await scan(), [
        'saves/Metroid.srm',
        'saves/snes/Zelda.srm',
        'saves/snes/core/Mario.srm',
      ], true);
    });

    test('a scanned folder that is itself a link keeps its own path', () async {
      await write('card/Zelda.srm');
      await link('linked', 'card');
      expectScan(await scan('linked'), ['linked/Zelda.srm'], true);
    });

    test('loops end: a link to itself, to the folder above, and two folders '
        'linking to each other', () async {
      await write('saves/Zelda.srm');
      await write('saves/a/Mario.srm');
      await write('card/Metroid.srm');
      await link('saves/a/up', 'saves');
      await link('saves/card', 'card');
      await link('card/back', 'saves');
      expectScan(await scan(), [
        'saves/Zelda.srm',
        'saves/a/Mario.srm',
        'saves/card/Metroid.srm',
      ], true);

      // Points at itself: it leads nowhere.
      await link('saves/self', 'saves/self');
      expect((await scan()).$1, contains('saves/self (link)'));
    });

    test('a folder reached twice is listed once: by its own path first, '
        'whatever its links are called', () async {
      await write('saves/m/Zelda.srm');
      await link('saves/a', 'saves/m');
      await link('saves/z', 'saves/m');
      expectScan(await scan(), ['saves/m/Zelda.srm'], true);
    });

    test('of two links to one folder, the first by name is the path, whatever '
        'order they were made in', () async {
      await write('card/Zelda.srm');
      for (final name in ['m', 'z', 'a', 'k']) {
        await link('saves/$name', 'card');
      }
      expectScan(await scan(), ['saves/a/Zelda.srm'], true);
    });

    test(
      'a link into a folder another link already listed adds nothing',
      () async {
        await write('card/snes/Zelda.srm');
        await link('saves/a', 'card');
        await link('saves/b', 'card/snes');
        expectScan(await scan(), ['saves/a/snes/Zelda.srm'], true);
      },
    );

    test('a link that leads nowhere is listed as a link, in a complete '
        'scan', () async {
      await write('saves/Zelda.srm');
      await link('saves/snes', 'not mounted/snes');
      expectScan(await scan(), ['saves/Zelda.srm', 'saves/snes (link)'], true);
      expect((await scan('saves', false)).$2, isTrue);
    });

    test('one inside a linked folder is too', () async {
      await write('card/Zelda.srm');
      await link('saves/card', 'card');
      await link('card/more', 'not mounted');
      expectScan(await scan(), [
        'saves/card/Zelda.srm',
        'saves/card/more (link)',
      ], true);
    });

    test('a linked folder that can\'t be listed makes the scan '
        'incomplete', () async {
      await write('card/Zelda.srm');
      await link('saves/card', 'card');
      await Process.run('chmod', ['000', at('card')]);
      try {
        await Directory(at('card')).list().toList();
        return markTestSkipped('This user reads any folder');
      } on FileSystemException {
        // As wanted.
      }
      expectScan(await scan(), [], false);
    });

    test('a link to a file is listed as a link, in a linked folder '
        'too', () async {
      await write('elsewhere.bin');
      await write('card/Zelda.srm');
      await link('saves/card', 'card');
      await link('saves/Mario.srm', 'elsewhere.bin');
      await link('card/Metroid.srm', 'elsewhere.bin');
      expectScan(await scan(), [
        'saves/Mario.srm (link)',
        'saves/card/Metroid.srm (link)',
        'saves/card/Zelda.srm',
      ], true);
      expect(
        await facts.md5(at('saves/card/Metroid.srm')),
        isA<FileHashUnreadable>(),
      );
      expect(await facts.md5(at('saves/card/Zelda.srm')), isA<FileHashed>());
    });

    test('a pipe in a linked folder is left out', () async {
      await write('card/Zelda.srm');
      final made = await Process.run('mkfifo', [at('card/Mario.srm')]);
      if (made.exitCode != 0) return markTestSkipped('No mkfifo');
      await link('saves/card', 'card');
      expectScan(await scan(), ['saves/card/Zelda.srm'], true);
    });

    test('behind a link that leads nowhere, a file is unknown and a scan '
        'incomplete, not absent and empty', () async {
      await link('gone', 'not mounted');
      expect(await facts.presence(at('gone/Zelda.srm')), isA<FileUnknown>());
      expect(await facts.md5(at('gone/Zelda.srm')), isA<FileHashUnreadable>());
      expect(
        await facts.presence(at('gone/snes/Zelda.srm')),
        isA<FileUnknown>(),
      );
      expectScan(await scan('gone'), [], false);
      expectScan(await scan('gone', false), [], false);
      expectScan(await scan('gone/snes'), [], false);
    });

    test(
      'a file missing from a linked folder that is there is absent',
      () async {
        await write('card/Zelda.srm');
        await link('saves/card', 'card');
        expect(
          await facts.presence(at('saves/card/Mario.srm')),
          isA<FileAbsent>(),
        );
        expect(
          await facts.presence(at('saves/card/snes/Mario.srm')),
          isA<FileAbsent>(),
        );
      },
    );

    test('a file\'s other paths are those by the links to a folder listed '
        'already', () async {
      await write('saves/m/n/Zelda.srm');
      await write('saves/Mario.srm');
      await link('saves/a', 'saves/m');
      await link('saves/m/b', 'saves/m/n');
      Future<Map<String, List<String>>> paths() async => {
        for (final file in (await facts.scan(saves)).files)
          p.relative(file.path, from: saves): [
            for (final other in file.otherPaths) p.relative(other, from: saves),
          ]..sort(),
      };
      expect(await paths(), {
        'Mario.srm': <String>[],
        'm/n/Zelda.srm': ['a/b/Zelda.srm', 'a/n/Zelda.srm', 'm/b/Zelda.srm'],
      });
      // A loop is gone round once, not for ever.
      await link('saves/m/up', 'saves');
      expect((await paths())['Mario.srm'], [
        'a/up/Mario.srm',
        'm/up/Mario.srm',
      ]);
    });

    test('many links to one folder give each file 32 other paths at most, '
        'those by one link first', () async {
      await write('saves/m/Zelda.srm');
      for (var i = 0; i < 12; i++) {
        await link('saves/l$i', 'saves');
      }
      final others = (await facts.scan(saves)).files.single.otherPaths;
      expect(others, hasLength(32));
      expect(
        others.take(12),
        unorderedEquals([
          for (var i = 0; i < 12; i++) at('saves/l$i/m/Zelda.srm'),
        ]),
      );
    });

    test('a file can be read when it may be opened, and never through a '
        'link', () async {
      await write('saves/Zelda.srm');
      await link('saves/Link.srm', 'saves/Zelda.srm');
      expect(await facts.canRead(at('saves/Zelda.srm')), isTrue);
      expect(await facts.canRead(at('saves/Link.srm')), isFalse);
      expect(await facts.canRead(at('saves/None.srm')), isFalse);
      expect(await facts.canRead(saves), isFalse);
      await Process.run('chmod', ['000', at('saves/Zelda.srm')]);
      if (await File(at('saves/Zelda.srm'))
          .readAsBytes()
          .then((_) => true, onError: (_) => false)) {
        return markTestSkipped('This user reads any file');
      }
      expect(await facts.canRead(at('saves/Zelda.srm')), isFalse);
    });

    test('two paths are one file only through links to folders', () async {
      await write('card/Zelda.srm');
      await write('saves/Zelda.srm');
      await link('saves/card', 'card');
      await link('saves/Link.srm', 'card/Zelda.srm');
      final file = at('card/Zelda.srm');
      expect(await facts.sameFile(file, at('saves/card/Zelda.srm')), isTrue);
      expect(await facts.sameFile(file, at('saves/Zelda.srm')), isFalse);
      expect(await facts.sameFile(file, at('saves/Link.srm')), isFalse);
      expect(await facts.sameFile(file, at('saves/None.srm')), isFalse);
    });

    test('a file missing under a linked folder that is empty is absent, and '
        'says so', () async {
      await Directory(at('card')).create();
      await link('saves/card', 'card');
      Matcher absent({required bool empty}) => isA<FileAbsent>().having(
        (a) => a.underEmptyLink,
        'under an empty link',
        empty,
      );
      final path = at('saves/card/Zelda.srm');
      expect(await facts.presence(path), absent(empty: true));
      expect(
        await facts.presence(at('saves/card/snes/Zelda.srm')),
        absent(empty: true),
      );
      // A folder that is no link, however empty.
      expect(await facts.presence(at('card/Zelda.srm')), absent(empty: false));
      await Directory(at('card/core')).create();
      expect(await facts.presence(path), absent(empty: false));
      expect(
        await facts.presence(at('saves/card/core/Zelda.srm')),
        absent(empty: false),
      );
    });

    test('under a link to where volumes are mounted, a missing volume is '
        'unknown, as by the direct path', () async {
      final media = at('media');
      await Directory(p.join(media, 'deck')).create(recursive: true);
      await link('saves/cards', 'media/deck');
      await link('saves/media', 'media');
      facts = IoLocalFileFacts(
        followFolderLinks: true,
        isVolumeHolder: (f) => p.equals(f, p.join(media, 'deck')),
      );
      await write('media/deck/OTHER/x');
      expect(
        await facts.presence(at('media/deck/CARD/Zelda.srm')),
        isA<FileUnknown>(),
      );
      expect(
        await facts.presence(at('saves/cards/CARD/Zelda.srm')),
        isA<FileUnknown>(),
      );
      expect(
        await facts.presence(at('saves/cards/OTHER/Zelda.srm')),
        isA<FileAbsent>(),
      );
      // The folder that holds volumes is itself missing.
      await Directory(p.join(media, 'deck')).delete(recursive: true);
      expect(
        await facts.presence(at('saves/media/deck/CARD/Zelda.srm')),
        isA<FileUnknown>(),
      );
    });

    test('with it off, nothing changes: a linked folder is not listed, and a '
        'link that leads nowhere is a link in a complete scan', () async {
      facts = IoLocalFileFacts(userName: contractUser);
      await write('card/Zelda.srm');
      await link('saves/none', 'not mounted');
      expectScan(await scan(), ['saves/none (link)'], true);
      expect(
        await facts.presence(at('saves/none/Zelda.srm')),
        isA<FileAbsent>(),
      );
      await link('saves/card', 'card');
      expectScan(await scan(), ['saves/none (link)'], false);
    });
  }, skip: Platform.isWindows ? 'links need rights on Windows' : false);
}
