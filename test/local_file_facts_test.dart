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
}
