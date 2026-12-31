import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/sync/engine/io_local_file_facts.dart';
import 'package:neostation/sync/engine/io_save_disk.dart';
import 'package:neostation/sync/engine/local_file_facts.dart';
import 'package:neostation/utils/kept_save_copy.dart' as kept;
import 'package:path/path.dart' as p;

// The run's disk (IoSaveDisk) on a real temporary folder: only regular
// files are read, written or replaced, and only the run's own files are
// removed.

List<int> _b(String text) => utf8.encode(text);

void main() {
  late Directory tmp;
  late String saves;
  const disk = IoSaveDisk();

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('neo344-io-');
    saves = p.join(tmp.path, 'saves');
    await Directory(saves).create();
  });

  tearDown(() async {
    await Process.run('chmod', ['-R', 'u+rwx', tmp.path]);
    await tmp.delete(recursive: true);
  });

  String at(String name) => p.join(saves, name);

  Future<String> file(String name, String text) async {
    final path = at(name);
    await File(path).writeAsBytes(_b(text), flush: true);
    return path;
  }

  Future<String> link(String name, String to) async {
    final path = at(name);
    await Link(path).create(to);
    return path;
  }

  Future<String?> text(String path) async {
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    return utf8.decode(await File(path).readAsBytes());
  }

  /// A file the app may not read; null when the test runs with rights to
  /// read it all the same.
  Future<String?> unreadable(String name, String content) async {
    final path = await file(name, content);
    await Process.run('chmod', ['000', path]);
    try {
      await File(path).readAsBytes();
      return null;
    } on FileSystemException {
      return path;
    }
  }

  /// A pipe; null where none can be made.
  Future<String?> pipe(String name) async {
    final path = at(name);
    final made = await Process.run('mkfifo', [path]);
    return made.exitCode == 0 ? path : null;
  }

  group('reading a file', () {
    test('gives its bytes and the time the file facts give', () async {
      final path = await file('Alpha.srm', 'save');
      final read = await disk.readRegular(path);
      expect(read!.bytes, _b('save'));
      expect(read.size, 4);
      final check = await IoLocalFileFacts().check(path);
      expect((check as FileChecked).fileTime, read.fileTime);
    });

    test('never reads through a link, a folder, a URI or nothing', () async {
      final target = await file('elsewhere.bin', 'not a save');
      expect(await disk.readRegular(await link('Alpha.srm', target)), isNull);
      expect(await disk.readRegular(saves), isNull);
      expect(await disk.readRegular(at('missing.srm')), isNull);
      expect(
        await disk.readRegular('content://provider/document/Alpha.srm'),
        isNull,
      );
    });

    test('reads nothing of a file it may not read', () async {
      if (Platform.isWindows) return markTestSkipped('chmod is POSIX');
      final path = await unreadable('Alpha.srm', 'save');
      if (path == null) return markTestSkipped('the test may read anything');
      expect(await disk.readRegular(path), isNull);
    });

    test('never reads a pipe', () async {
      if (Platform.isWindows) return markTestSkipped('mkfifo is POSIX');
      final path = await pipe('Alpha.srm');
      if (path == null) return markTestSkipped('mkfifo is not available');
      // Reading a pipe with no writer waits for ever: this must not.
      expect(await disk.readRegular(path), isNull);
      expect(await disk.uploadSource(path), isNull);
    });
  });

  group('a file to upload', () {
    test('is the file itself, named as it is', () async {
      final path = await file('Alpha.srm', 'save');
      expect((await disk.uploadSource(path))!.path, path);
    });

    test('is never a link, a folder, a URI or nothing', () async {
      final target = await file('elsewhere.bin', 'not a save');
      expect(await disk.uploadSource(await link('Alpha.srm', target)), isNull);
      expect(await disk.uploadSource(saves), isNull);
      expect(await disk.uploadSource(at('missing.srm')), isNull);
      expect(
        await disk.uploadSource('content://provider/document/Alpha.srm'),
        isNull,
      );
    });
  });

  group('the side file', () {
    test('is written beside the save, under the name no scan takes for a '
        'save', () async {
      final target = at('Alpha.srm');
      final side = await disk.writeSide(target, _b('download'));
      expect(side, kept.neoSyncPartialPath(target));
      expect(kept.isKeptCopyPath(side!), isTrue);
      expect(await text(side), 'download');
      expect(await text(target), isNull);
    });

    test('replaces a stale side file left by a run cut short', () async {
      final target = at('Alpha.srm');
      await File(kept.neoSyncPartialPath(target))
          .writeAsBytes(_b('cut short, longer'));
      final side = await disk.writeSide(target, _b('download'));
      expect(await text(side!), 'download');
    });

    test('is never written through a link or over a folder', () async {
      final target = at('Alpha.srm');
      final victim = await file('elsewhere.bin', 'not a save');
      await Link(kept.neoSyncPartialPath(target)).create(victim);
      expect(await disk.writeSide(target, _b('download')), isNull);
      expect(await text(victim), 'not a save');

      final other = at('Beta.srm');
      await Directory(kept.neoSyncPartialPath(other)).create();
      expect(await disk.writeSide(other, _b('download')), isNull);
    });

    test('is removed only when it is a plain side file', () async {
      final save = await file('Alpha.srm', 'save');
      expect(await disk.discardSide(save), isFalse);
      expect(await text(save), 'save');

      final victim = await file('elsewhere.bin', 'not a save');
      final linked = kept.neoSyncPartialPath(at('Beta.srm'));
      await Link(linked).create(victim);
      expect(await disk.discardSide(linked), isFalse);
      expect(await text(victim), 'not a save');
      expect(
        await FileSystemEntity.type(linked, followLinks: false),
        FileSystemEntityType.link,
      );

      final side = (await disk.writeSide(at('Gamma.srm'), _b('download')))!;
      expect(await disk.discardSide(side), isTrue);
      expect(await File(side).exists(), isFalse);
    });
  });

  group('the rename into place', () {
    test('replaces an existing file', () async {
      final target = await file('Alpha.srm', 'before');
      final side = (await disk.writeSide(target, _b('download')))!;
      expect(await disk.replace(side, target), isTrue);
      expect(await text(target), 'download');
      expect(await File(side).exists(), isFalse);
    });

    test('makes a file where there was none', () async {
      final target = at('Alpha.srm');
      final side = (await disk.writeSide(target, _b('download')))!;
      expect(await disk.replace(side, target), isTrue);
      expect(await text(target), 'download');
    });

    test('replaces nothing at a link, and writes nothing through it', () async {
      final victim = await file('elsewhere.bin', 'not a save');
      final target = await link('Alpha.srm', victim);
      final side = (await disk.writeSide(target, _b('download')))!;
      expect(await disk.replace(side, target), isFalse);
      expect(
        await FileSystemEntity.type(target, followLinks: false),
        FileSystemEntityType.link,
      );
      expect(await text(victim), 'not a save');
      expect(await text(side), 'download');
    });

    test('replaces no folder or pipe', () async {
      final folder = at('Alpha.srm');
      await Directory(folder).create();
      final side = (await disk.writeSide(folder, _b('download')))!;
      expect(await disk.replace(side, folder), isFalse);
      expect(
        await FileSystemEntity.type(folder, followLinks: false),
        FileSystemEntityType.directory,
      );

      if (Platform.isWindows) return;
      final fifo = await pipe('Beta.srm');
      if (fifo == null) return;
      final pipeSide = (await disk.writeSide(fifo, _b('download')))!;
      expect(await disk.replace(pipeSide, fifo), isFalse);
    });

    test('takes only a side file', () async {
      final target = await file('Alpha.srm', 'before');
      final other = await file('Beta.srm', 'another save');
      expect(await disk.replace(other, target), isFalse);
      expect(await text(target), 'before');
      expect(await text(other), 'another save');
    });

    test('renames over a file it may not read: the run reads it first, and '
        'refuses it there', () async {
      if (Platform.isWindows) return markTestSkipped('chmod is POSIX');
      final target = await unreadable('Alpha.srm', 'before');
      if (target == null) return markTestSkipped('the test may read anything');
      expect(await disk.readRegular(target), isNull);
      final side = (await disk.writeSide(target, _b('download')))!;
      expect(await disk.replace(side, target), isTrue);
      expect(await text(target), 'download');
    });
  });

  group('a fresh kept copy', () {
    test(
      'is removed only when it is a plain file named as a kept copy',
      () async {
        final copy = await file(
          'Alpha.srm.local-20261218-120000.neosync.bak',
          'old',
        );
        expect(await disk.discardFreshCopy(copy), isTrue);
        expect(await File(copy).exists(), isFalse);

        final save = await file('Alpha.srm', 'save');
        expect(await disk.discardFreshCopy(save), isFalse);
        expect(await text(save), 'save');

        final side = (await disk.writeSide(at('Beta.srm'), _b('download')))!;
        expect(await disk.discardFreshCopy(side), isFalse);

        final victim = await file('elsewhere.bin', 'not a save');
        final linked = await link('Gamma.srm.romm-local-last', victim);
        expect(await disk.discardFreshCopy(linked), isFalse);
        expect(await text(victim), 'not a save');
      },
    );
  });

  group('a new save\'s folder', () {
    test('is made, with the folders above it', () async {
      final folder = p.join(saves, 'nes', 'cards');
      expect(await disk.ensureFolder(folder), isTrue);
      expect(await Directory(folder).exists(), isTrue);
      expect(await disk.ensureFolder(folder), isTrue);
    });

    test('is never a link or a file', () async {
      final real = p.join(tmp.path, 'real');
      await Directory(real).create();
      final linked = at('linked');
      await Link(linked).create(real);
      expect(await disk.ensureFolder(linked), isFalse);
      expect(await disk.ensureFolder(await file('a file', 'x')), isFalse);
      expect(await disk.ensureFolder('content://provider/tree/saves'), isFalse);
    });
  });

  group('with folder links followed', () {
    const disk = IoSaveDisk(followFolderLinks: true);
    late String card;

    setUp(() async {
      card = p.join(tmp.path, 'card');
      await Directory(card).create();
    });

    Future<FileSystemEntityType> typeOf(String path) =>
        FileSystemEntity.type(path, followLinks: false);

    test('a new save\'s folder may be a link to a folder, or be made inside '
        'one', () async {
      final linked = await link('snes', card);
      expect(await disk.ensureFolder(linked), isTrue);
      expect(await typeOf(linked), FileSystemEntityType.link);
      expect(await disk.ensureFolder(p.join(linked, 'core')), isTrue);
      expect(
        await typeOf(p.join(card, 'core')),
        FileSystemEntityType.directory,
      );
      expect(await disk.ensureFolder(at('plain')), isTrue);
    });

    test('a link to a file or to nothing is no folder, and nothing is made '
        'through it', () async {
      final toFile = await link('to a file', await file('a file', 'x'));
      expect(await disk.ensureFolder(toFile), isFalse);
      expect(await disk.ensureFolder(p.join(toFile, 'core')), isFalse);

      final missing = p.join(tmp.path, 'not mounted');
      final toNothing = await link('to nothing', missing);
      expect(await disk.ensureFolder(toNothing), isFalse);
      expect(await disk.ensureFolder(p.join(toNothing, 'core')), isFalse);
      expect(await typeOf(missing), FileSystemEntityType.notFound);
      expect(await typeOf(toNothing), FileSystemEntityType.link);
      expect(await disk.ensureFolder(at('a file')), isFalse);
      expect(await disk.ensureFolder('content://provider/tree/saves'), isFalse);
    });

    test('a save inside a linked folder is read, uploaded, replaced and its '
        'files removed as any other', () async {
      final target = p.join(await link('snes', card), 'Alpha.srm');
      final side = (await disk.writeSide(target, _b('one')))!;
      expect(p.dirname(side), p.dirname(target));
      expect(await disk.replace(side, target), isTrue);
      expect(await text(p.join(card, 'Alpha.srm')), 'one');
      expect((await disk.readRegular(target))!.bytes, _b('one'));
      expect((await disk.uploadSource(target))!.path, target);
      final unused = (await disk.writeSide(target, _b('two')))!;
      expect(await disk.discardSide(unused), isTrue);
      final copy = '$target.local-20261218-120000.neosync.bak';
      await File(copy).writeAsBytes(_b('old'));
      expect(await disk.discardFreshCopy(copy), isTrue);
      expect(await Directory(card).list().length, 1);
    });

    test('a file link inside a linked folder is still refused', () async {
      final victim = await file('elsewhere.bin', 'not a save');
      final target = p.join(await link('snes', card), 'Alpha.srm');
      await Link(target).create(victim);
      expect(await disk.readRegular(target), isNull);
      expect(await disk.uploadSource(target), isNull);
      final side = (await disk.writeSide(target, _b('download')))!;
      expect(await disk.replace(side, target), isFalse);
      expect(await text(victim), 'not a save');
    });

    test('a folder link changed between the side file and the rename moves '
        'nothing', () async {
      final other = p.join(tmp.path, 'other');
      await Directory(other).create();
      final linked = await link('snes', card);
      final target = p.join(linked, 'Alpha.srm');
      final side = (await disk.writeSide(target, _b('download')))!;
      await Link(linked).update(other);
      expect(await disk.replace(side, target), isFalse);
      expect(await Directory(other).list().isEmpty, isTrue);
      expect(await text(p.join(card, 'Alpha.srm')), isNull);
    });
  }, skip: Platform.isWindows ? 'links need rights on Windows' : false);

  test('a tidy never throws, even for a folder that isn\'t there', () async {
    await disk.tidy(
      p.join(tmp.path, 'missing', 'Alpha.srm'),
      sources: kept.neoSyncKeptCopySources,
      justKept: const {},
    );
  });
}
