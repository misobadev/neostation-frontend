import 'dart:io';

import 'package:neostation/utils/cloud_copy_backup_name.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// NeoSync and RomM keep copies of saves they are about to replace, beside the
/// save, but nothing in the app showed them: putting one back meant renaming
/// files by hand. These cover reading those copies' names, finding a save's
/// copies, and putting one back so the next sync uploads it.
void main() {
  group('reading a kept copy name', () {
    test('the other device\'s copy, with the time it was saved there', () {
      final save = p.join('saves', 'Zelda.srm');
      final copy = cloudCopyBackupPath(
        save,
        modifiedAt: DateTime.utc(2026, 11, 8, 13, 4, 5).millisecondsSinceEpoch,
      );
      final name = parseKeptCopyPath(copy)!;
      expect(name.savePath, save);
      expect(name.source, KeptCopySource.otherDevice);
      expect(name.stampedAt, DateTime.utc(2026, 11, 8, 13, 4, 5));
    });

    test('the other device\'s copy named by checksum, or with no tag', () {
      final save = p.join('saves', 'Zelda.srm');
      for (final copy in [
        cloudCopyBackupPath(save, modifiedAt: null, checksum: 'abc123def4567'),
        cloudCopyBackupPath(save, modifiedAt: null),
      ]) {
        final name = parseKeptCopyPath(copy)!;
        expect(name.savePath, save, reason: copy);
        expect(name.source, KeptCopySource.otherDevice, reason: copy);
        expect(name.stampedAt, isNull, reason: copy);
      }
    });

    test('this device\'s copy from before a download', () {
      final save = p.join('saves', 'Zelda.srm');
      final name = parseKeptCopyPath('$save.neosync.bak')!;
      expect(name.savePath, save);
      expect(name.source, KeptCopySource.beforeDownload);
      expect(name.stampedAt, isNull);
    });

    test('RomM\'s slot for a memory card from before a download, with no '
        'time', () {
      final card = p.join('saves', 'Mcd001.ps2');
      final name = parseKeptCopyPath(rommLocalSlotPath(card))!;
      expect(name.savePath, card);
      expect(name.source, KeptCopySource.rommBeforeDownload);
      expect(name.stampedAt, isNull);
    });

    test('RomM\'s copy from a memory card\'s first sync, with its time', () {
      final card = p.join('saves', 'Mcd001.ps2');
      // Named so by builds before NEO-283; still read, so never synced.
      final name = parseKeptCopyPath('$card.romm-first-2026-11-23_12-30-05')!;
      expect(name.savePath, card);
      expect(name.source, KeptCopySource.rommBeforeDownload);
      expect(name.stampedAt, DateTime(2026, 11, 23, 12, 30, 5));
      expect(name.firstSync, isTrue);
    });

    // NEO-283: one name for both providers, which every listing since
    // v0.14.0 skips (it ends in `.neosync.bak`).
    test('a first-sync copy, with the time it was kept, as its name is '
        'built', () {
      final card = p.join('saves', 'Mcd001.ps2');
      final at = DateTime.utc(2026, 11, 23, 12, 30, 5);
      final copy = firstSyncCopyPath(card, at);
      expect(p.basename(copy), 'Mcd001.ps2.first-20261123-123005.neosync.bak');
      final name = parseKeptCopyPath(copy)!;
      expect(name.savePath, card);
      expect(name.source, KeptCopySource.firstSync);
      expect(name.stampedAt, at);
      expect(name.firstSync, isTrue);
      expect(name.launch, isFalse);
      expect(isKeptCopyPath(copy), isTrue);

      final second = firstSyncCopyPath(card, at, attempt: 2);
      expect(
        p.basename(second),
        'Mcd001.ps2.first-20261123-123005-2.neosync.bak',
      );
      final secondName = parseKeptCopyPath(second)!;
      expect(secondName.savePath, card);
      expect(secondName.source, KeptCopySource.firstSync);
      expect(secondName.stampedAt, at);
      expect(secondName.firstSync, isTrue);
    });

    test('a first-sync copy\'s name holds UTC, whatever time it is given', () {
      final local = DateTime(2026, 11, 23, 12, 30, 5);
      final name = parseKeptCopyPath(firstSyncCopyPath('Zelda.srm', local))!;
      expect(name.stampedAt, local.toUtc());
    });

    test('a first-sync copy is read whatever the case of its name', () {
      final name = parseKeptCopyPath(
        p.join('saves', 'MCD001.PS2.FIRST-20261123-123005.NEOSYNC.BAK'),
      )!;
      expect(name.savePath, p.join('saves', 'MCD001.PS2'));
      expect(name.source, KeptCopySource.firstSync);
      expect(name.stampedAt, DateTime.utc(2026, 11, 23, 12, 30, 5));
      expect(name.firstSync, isTrue);
    });

    test('a first-sync copy is not read as the single slot of a save named '
        'after it; the single slot still is one', () {
      final save = p.join('saves', 'Zelda.srm');
      final first = parseKeptCopyPath(
        '$save.first-20261123-123005.neosync.bak',
      )!;
      expect(first.savePath, save);
      final slot = parseKeptCopyPath('$save.neosync.bak')!;
      expect(slot.savePath, save);
      expect(slot.source, KeptCopySource.beforeDownload);
      expect(slot.stampedAt, isNull);
      expect(slot.firstSync, isFalse);
    });

    test('a RomM conflict copy, with the local time it was kept', () {
      final save = p.join('saves', 'Zelda.srm');
      final name = parseKeptCopyPath(
        '$save.romm-conflict-2026-11-06_18-32-44',
      )!;
      expect(name.savePath, save);
      expect(name.source, KeptCopySource.serverConflict);
      expect(name.stampedAt, DateTime(2026, 11, 6, 18, 32, 44));
    });

    test('a save replaced by a restore, as its name is built', () {
      final save = p.join('saves', 'Zelda.srm');
      final at = DateTime.utc(2026, 11, 10, 9, 8, 7);
      final copy = replacedCopyPath(save, at);
      expect(
        p.basename(copy),
        'Zelda.srm.replaced-20261110-090807.neosync.bak',
      );
      final name = parseKeptCopyPath(copy)!;
      expect(name.savePath, save);
      expect(name.source, KeptCopySource.replaced);
      expect(name.stampedAt, at);
      final second = parseKeptCopyPath(replacedCopyPath(save, at, attempt: 2))!;
      expect(second.savePath, save);
      expect(second.source, KeptCopySource.replaced);
    });

    test('a local time is read as UTC for the replaced name', () {
      final local = DateTime(2026, 11, 10, 9, 8, 7);
      final name = parseKeptCopyPath(replacedCopyPath('Zelda.srm', local))!;
      expect(name.stampedAt, local.toUtc());
    });

    test('saves and other files are not kept copies', () {
      for (final path in [
        p.join('saves', 'Zelda.srm'),
        p.join('saves', 'Zelda.state1.png'),
        p.join('saves', '.neosync.bak'),
        p.join('saves', 'Zelda.srm.romm-conflict-'),
      ]) {
        expect(parseKeptCopyPath(path), isNull, reason: path);
      }
    });

    test('a copy of a kept copy is not a copy of a save', () {
      for (final path in [
        p.join(
          'saves',
          'Zelda.srm.romm-conflict-2026-11-06_18-32-44.neosync.bak',
        ),
        p.join('saves', 'Zelda.srm.neosync.bak.neosync.bak'),
        p.join(
          'saves',
          'Zelda.srm.romm-conflict-2026-11-06_18-32-44'
              '.first-20261123-123005.neosync.bak',
        ),
        p.join(
          'saves',
          'Zelda.srm.local-20261112-110705.neosync.bak'
              '.first-20261123-123005.neosync.bak',
        ),
      ]) {
        expect(parseKeptCopyPath(path), isNull, reason: path);
        expect(isKeptCopyPath(path), isTrue, reason: path);
      }
    });

    test('the file a NeoSync download is written to before it takes the '
        'save\'s place is skipped by every listing and is no kept copy', () {
      final save = p.join('saves', 'PS2', 'Mcd001.ps2');
      for (final path in [
        neoSyncPartialPath(save),
        p.join('saves', 'PS2', 'MCD001.PS2.NEOSYNC-PARTIAL'),
      ]) {
        expect(isKeptCopyPath(path), isTrue, reason: path);
        expect(parseKeptCopyPath(path), isNull, reason: path);
      }
    });

    test('a folder name never makes a copy', () {
      final path = p.join('saves', 'old.neosync.bak', 'Zelda.srm');
      expect(parseKeptCopyPath(path), isNull);
      expect(isKeptCopyPath(path), isFalse);
    });

    test('every kept copy is recognised for the save listings to skip', () {
      final save = p.join('saves', 'Zelda.srm');
      for (final path in [
        '$save.neosync.bak',
        cloudCopyBackupPath(save, modifiedAt: 1),
        '$save.romm-conflict-2026-11-06_18-32-44',
        replacedCopyPath(save, DateTime.utc(2026)),
        p.join('saves', 'ZELDA.SRM.NEOSYNC.BAK'),
        rommLocalSlotPath(save),
        '$save.romm-first-2026-11-23_12-00-00',
        firstSyncCopyPath(save, DateTime.utc(2026, 11, 23, 12)),
      ]) {
        expect(isKeptCopyPath(path), isTrue, reason: path);
      }
      expect(isKeptCopyPath(save), isFalse);
    });
  });

  test('PS2 and Dreamcast memory cards are told apart from game saves', () {
    for (final path in [
      p.join('saves', 'Mcd001.ps2'),
      p.join('custom', 'memcards', 'SLUS-1234.PS2'),
      p.join('saves', 'dc', 'vmu_save_A1.bin'),
    ]) {
      expect(isSharedMemoryCard(path), isTrue, reason: path);
    }
    for (final path in [
      p.join('saves', 'Zelda.srm'),
      p.join('saves', 'vmu_save_A1.srm'),
      p.join('saves', 'game.bin'),
      p.join('ps2', 'Zelda.srm'),
    ]) {
      expect(isSharedMemoryCard(path), isFalse, reason: path);
    }
  });

  test('a card of its own system is a memory card; a save state, or '
      'another system\'s card, is not', () {
    for (final (system, path) in [
      ('ps2', p.join('saves', 'Mcd001.ps2')),
      ('ps2', p.join('custom', 'memcards', 'SLUS-1234.PS2')),
      ('dc', p.join('saves', 'dc', 'vmu_save_A1.bin')),
      ('dc', p.join('system', 'dc', 'VMU_SAVE_B2.BIN')),
    ]) {
      expect(isSystemMemoryCard(system, path), isTrue, reason: path);
    }
    for (final (system, path) in [
      ('ps2', p.join('states', 'LRPS2', 'Game.state')),
      ('ps2', p.join('states', 'Game.state.auto')),
      ('dc', p.join('states', 'Flycast', 'Game.state1')),
      ('dc', p.join('saves', 'Game.A1.bin')),
      // Another system's card.
      ('ps2', p.join('saves', 'dc', 'vmu_save_A1.bin')),
      ('dc', p.join('saves', 'Mcd001.ps2')),
      // A system whose games don't share cards.
      ('psx', p.join('saves', 'Mcd001.ps2')),
      (null, p.join('saves', 'vmu_save_A1.bin')),
    ]) {
      expect(isSystemMemoryCard(system, path), isFalse, reason: path);
    }
  });

  group('finding a save\'s copies', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_copies_');
    });

    tearDown(() async {
      if (!Platform.isWindows) {
        await Process.run('chmod', ['-R', 'u+rwx', root.path]);
      }
      await root.delete(recursive: true);
    });

    File write(String relative, List<int> bytes, {DateTime? modified}) {
      final file = File(p.join(root.path, relative));
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(bytes);
      if (modified != null) file.setLastModifiedSync(modified);
      return file;
    }

    const all = {
      KeptCopySource.otherDevice,
      KeptCopySource.beforeDownload,
      KeptCopySource.serverConflict,
      KeptCopySource.replaced,
    };

    test(
      'lists the copies beside a save, with their sizes and dates',
      () async {
        final save = write('Zelda.srm', [1, 2, 3]);
        final cloudAt = DateTime.utc(2026, 11, 8, 13, 4, 5);
        final cloud = write(
          p.basename(
            cloudCopyBackupPath(
              save.path,
              modifiedAt: cloudAt.millisecondsSinceEpoch,
            ),
          ),
          [9, 9, 9, 9],
        );
        final beforeAt = DateTime(2026, 11, 1, 10);
        final before = write('Zelda.srm.neosync.bak', [1], modified: beforeAt);

        final groups = await keptCopiesBeside([save.path], sources: all);
        expect(groups, hasLength(1));
        final group = groups.single;
        expect(group.savePath, save.path);
        expect(group.saveExists, isTrue);
        expect(group.saveSize, 3);
        final byPath = {for (final c in group.copies) c.path: c};
        expect(byPath.keys, unorderedEquals([cloud.path, before.path]));
        expect(byPath[cloud.path]!.source, KeptCopySource.otherDevice);
        expect(byPath[cloud.path]!.size, 4);
        expect(byPath[cloud.path]!.date, cloudAt);
        expect(byPath[before.path]!.source, KeptCopySource.beforeDownload);
        expect(byPath[before.path]!.date, beforeAt);
      },
    );

    test('the newest copy comes first', () async {
      final save = write('Zelda.srm', [1]);
      write('Zelda.srm.neosync.bak', [2], modified: DateTime(2026, 1, 1));
      write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [3]);
      write(p.basename(replacedCopyPath(save.path, DateTime(2026, 3, 1))), [4]);
      final copies = (await keptCopiesBeside([
        save.path,
      ], sources: all)).single.copies;
      expect(copies.map((c) => c.source).toList(), [
        KeptCopySource.serverConflict,
        KeptCopySource.replaced,
        KeptCopySource.beforeDownload,
      ]);
    });

    test('only the sources asked for', () async {
      final save = write('Zelda.srm', [1]);
      write('Zelda.srm.neosync.bak', [2]);
      write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [3]);
      final groups = await keptCopiesBeside(
        [save.path],
        sources: {KeptCopySource.serverConflict},
      );
      expect(groups.single.copies.single.source, KeptCopySource.serverConflict);
    });

    test('can skip reading the copies, for a count', () async {
      final save = write('Zelda.srm', [1, 2, 3]);
      write('Zelda.srm.neosync.bak', [1, 2, 3]);
      final copies = (await keptCopiesBeside(
        [save.path],
        sources: all,
        compareWithSave: false,
      )).single.copies;
      expect(copies.single.sameAsSave, isFalse);
    });

    test('says which copy holds the same bytes as the save', () async {
      final save = write('Zelda.srm', [1, 2, 3]);
      final same = write('Zelda.srm.neosync.bak', [1, 2, 3]);
      final sameSize = write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [
        3,
        2,
        1,
      ]);
      final copies = (await keptCopiesBeside([
        save.path,
      ], sources: all)).single.copies;
      final byPath = {for (final c in copies) c.path: c};
      expect(byPath[same.path]!.sameAsSave, isTrue);
      expect(byPath[sameSize.path]!.sameAsSave, isFalse);
    });

    test('never takes a longer-named game\'s copies', () async {
      final save = write('Zelda.srm', [1]);
      write('Zelda II.srm.neosync.bak', [2]);
      write('Zelda.srm2.neosync.bak', [2]);
      final groups = await keptCopiesBeside([save.path], sources: all);
      expect(groups, isEmpty);
    });

    test('a copy that is a link is left out', () async {
      if (Platform.isWindows) return;
      final save = write('Zelda.srm', [1]);
      final real = write('Zelda.srm.neosync.bak', [2]);
      final outside = await Directory.systemTemp.createTemp('kept_outside_');
      addTearDown(() => outside.delete(recursive: true));
      final elsewhere = File(p.join(outside.path, 'other'))
        ..writeAsBytesSync([9]);
      Link(p.join(root.path, 'Zelda.srm.romm-conflict-2026-06-01_00-00-00'))
          .createSync(elsewhere.path);
      final groups = await keptCopiesBeside([save.path], sources: all);
      expect(groups.single.copies.map((c) => c.path), [real.path]);
    });

    test('a save without copies is left out', () async {
      final a = write('A.srm', [1]);
      final b = write('B.srm', [1]);
      write('B.srm.neosync.bak', [2]);
      final groups = await keptCopiesBeside([a.path, b.path], sources: all);
      expect(groups.map((g) => g.savePath), [b.path]);
    });

    test('a save listed twice is grouped once', () async {
      final save = write('Zelda.srm', [1]);
      write('Zelda.srm.neosync.bak', [2]);
      final groups = await keptCopiesBeside([
        save.path,
        p.join(root.path, '.', 'Zelda.srm'),
      ], sources: all);
      expect(groups, hasLength(1));
      expect(groups.single.copies, hasLength(1));
    });

    test(
      'lists every copy under folders, even of a save that is gone',
      () async {
        write(p.join('saves', 'snes', 'Zelda.srm'), [1]);
        final kept = write(p.join('saves', 'snes', 'Zelda.srm.neosync.bak'), [
          2,
        ]);
        final orphan = write(
          p.join('states', 'Metroid.state.romm-conflict-2026-06-01_00-00-00'),
          [3],
        );
        write(p.join('states', 'Metroid.state1'), [4]);
        final paths = await listKeptCopyPaths([
          p.join(root.path, 'saves'),
          p.join(root.path, 'states'),
          p.join(root.path, 'missing'),
        ]);
        expect(paths, unorderedEquals([kept.path, orphan.path]));

        final groups = await groupKeptCopies(paths, sources: all);
        final gone = groups.singleWhere(
          (g) => g.savePath == p.join(root.path, 'states', 'Metroid.state'),
        );
        expect(gone.saveExists, isFalse);
        expect(gone.saveSize, isNull);
        expect(gone.copies.single.sameAsSave, isFalse);
      },
    );

    test('only the top level of a folder, when asked', () async {
      final top = write(p.join('dc', 'vmu_save_A1.bin.neosync.bak'), [1]);
      write(p.join('dc', 'textures', 'T1', 'tex.png.neosync.bak'), [2]);
      write(p.join('dc', 'textures', 'gone.bin.neosync.bak'), [3]);

      expect(
        await listKeptCopyPaths([p.join(root.path, 'dc')], recursive: false),
        [top.path],
      );
      expect(
        await goneSavesWithKeptCopies([
          p.join(root.path, 'dc'),
        ], recursive: false),
        [p.join(root.path, 'dc', 'vmu_save_A1.bin')],
      );
    });

    test('a save that is gone is found by its copies', () async {
      write(p.join('saves', 'Zelda.srm'), [1]);
      write(p.join('saves', 'Zelda.srm.neosync.bak'), [2]);
      write(p.join('saves', 'snes', 'Metroid.srm.neosync.bak'), [3]);
      write(
        p.join(
          'saves',
          'snes',
          'Metroid.srm.romm-conflict-2026-06-01_00-00-00',
        ),
        [4],
      );
      expect(await goneSavesWithKeptCopies([p.join(root.path, 'saves')]), [
        p.join(root.path, 'saves', 'snes', 'Metroid.srm'),
      ]);
    });

    test('a folder listed inside another is listed once', () async {
      final kept = write(p.join('saves', 'snes', 'Zelda.srm.neosync.bak'), [2]);
      final paths = await listKeptCopyPaths([
        p.join(root.path, 'saves'),
        p.join(root.path, 'saves', 'snes'),
      ]);
      expect(paths, [kept.path]);
    });

    // A link planted in a shared save folder would aim the list, and the
    // tidy after it, at another folder.
    test('a link to a folder is not followed', () async {
      if (Platform.isWindows) return;
      final kept = write(p.join('saves', 'Zelda.srm.neosync.bak'), [2]);
      final outside = await Directory.systemTemp.createTemp('kept_outside_');
      addTearDown(() => outside.delete(recursive: true));
      File(p.join(outside.path, 'Metroid.srm.neosync.bak'))
          .writeAsBytesSync([3]);
      Link(p.join(root.path, 'saves', 'elsewhere')).createSync(outside.path);
      final paths = await listKeptCopyPaths([p.join(root.path, 'saves')]);
      expect(paths, [kept.path]);
    });

    test('an unreadable subfolder does not hide the rest', () async {
      if (Platform.isWindows) return;
      final kept = write(p.join('saves', 'Zelda.srm.neosync.bak'), [2]);
      write(p.join('saves', 'locked', 'Metroid.srm.neosync.bak'), [2]);
      await Process.run('chmod', ['000', p.join(root.path, 'saves', 'locked')]);
      final paths = await listKeptCopyPaths([p.join(root.path, 'saves')]);
      expect(paths, [kept.path]);
    });
  });

  group('restoring a copy', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_restore_');
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    File write(String name, List<int> bytes, {DateTime? modified}) {
      final file = File(p.join(root.path, name));
      file.writeAsBytesSync(bytes);
      if (modified != null) file.setLastModifiedSync(modified);
      return file;
    }

    final old = DateTime(2026, 1, 1);

    test('writes the copy over the save with a fresh time, and keeps the '
        'save it replaced', () async {
      final save = write('Zelda.srm', [1, 1], modified: old);
      final copy = write('Zelda.srm.neosync.bak', [2, 2, 2], modified: old);
      final before = DateTime.now().subtract(const Duration(seconds: 2));

      final result = await restoreKeptCopy(
        copy.path,
        now: DateTime.utc(2026, 11, 10, 9, 8, 7),
      );

      expect(save.readAsBytesSync(), [2, 2, 2]);
      // A rename would keep the copy's old time, and then neither provider
      // takes the save as changed here: RomM pulls the server's copy over it.
      expect(save.lastModifiedSync().isAfter(before), isTrue);
      expect(result.savePath, save.path);
      expect(
        p.basename(result.replacedCopyPath!),
        'Zelda.srm.replaced-20261110-090807.neosync.bak',
      );
      expect(File(result.replacedCopyPath!).readAsBytesSync(), [1, 1]);
      // Restore leaves the copy; the tidy after it is the caller's.
      expect(copy.readAsBytesSync(), [2, 2, 2]);
    });

    test('the replaced save never overwrites an earlier one', () async {
      write('Zelda.srm', [1]);
      final a = write('Zelda.srm.neosync.bak', [2]);
      final b = write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [3]);
      final at = DateTime.utc(2026, 11, 10);
      final first = await restoreKeptCopy(a.path, now: at);
      final second = await restoreKeptCopy(b.path, now: at);
      expect(second.replacedCopyPath, isNot(first.replacedCopyPath));
      expect(File(first.replacedCopyPath!).readAsBytesSync(), [1]);
      expect(File(second.replacedCopyPath!).readAsBytesSync(), [2]);
      expect(
        parseKeptCopyPath(second.replacedCopyPath!)!.source,
        KeptCopySource.replaced,
      );
    });

    test('undo: restoring the replaced copy puts the save back', () async {
      final save = write('Zelda.srm', [1]);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      final first = await restoreKeptCopy(copy.path);
      await restoreKeptCopy(first.replacedCopyPath!);
      expect(save.readAsBytesSync(), [1]);
    });

    test('a save that is gone is written, with nothing to keep', () async {
      final copy = write('Zelda.srm.neosync.bak', [2]);
      final result = await restoreKeptCopy(copy.path);
      expect(File(p.join(root.path, 'Zelda.srm')).readAsBytesSync(), [2]);
      expect(result.replacedCopyPath, isNull);
    });

    test('a copy with the save\'s bytes changes nothing', () async {
      final save = write('Zelda.srm', [1], modified: old);
      final copy = write('Zelda.srm.neosync.bak', [1]);
      final result = await restoreKeptCopy(copy.path);
      expect(result.replacedCopyPath, isNull);
      expect(save.lastModifiedSync(), old);
      expect(root.listSync(), hasLength(2));
    });

    test('a failed write puts the save back as it was', () async {
      final save = write('Zelda.srm', [1, 1, 1]);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      var writes = 0;
      await expectLater(
        restoreKeptCopy(
          copy.path,
          writeBytes: (file, bytes) async {
            writes++;
            if (writes == 2) {
              // The save, half written.
              await file.writeAsBytes([9]);
              throw const FileSystemException('disk full');
            }
            await file.writeAsBytes(bytes, flush: true);
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(save.readAsBytesSync(), [1, 1, 1]);
      expect(
        root.listSync().map((e) => p.basename(e.path)),
        unorderedEquals(['Zelda.srm', 'Zelda.srm.neosync.bak']),
        reason: 'the save is back, so no copy of it is needed',
      );
    });

    test('a replaced copy cut short is removed, and the save left as it '
        'was', () async {
      final save = write('Zelda.srm', [1, 1, 1]);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      await expectLater(
        restoreKeptCopy(
          copy.path,
          writeBytes: (file, bytes) async {
            await file.writeAsBytes([9]);
            throw const FileSystemException('disk full');
          },
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(save.readAsBytesSync(), [1, 1, 1]);
      expect(
        root.listSync().map((e) => p.basename(e.path)),
        unorderedEquals(['Zelda.srm', 'Zelda.srm.neosync.bak']),
      );
    });

    test('when putting the save back fails too, the first error is the one '
        'reported', () async {
      write('Zelda.srm', [1, 1, 1]);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      var writes = 0;
      await expectLater(
        restoreKeptCopy(
          copy.path,
          writeBytes: (file, bytes) async {
            writes++;
            if (writes == 2) throw const FileSystemException('first');
            if (writes == 3) throw const FileSystemException('second');
            await file.writeAsBytes(bytes, flush: true);
          },
        ),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.message,
            'message',
            'first',
          ),
        ),
      );
      final replaced = root.listSync().whereType<File>().where(
        (f) => parseKeptCopyPath(f.path)?.source == KeptCopySource.replaced,
      );
      expect(replaced.single.readAsBytesSync(), [
        1,
        1,
        1,
      ], reason: 'the replaced copy still holds the save');
    });

    test('a copy that can\'t be read changes nothing', () async {
      final save = write('Zelda.srm', [1]);
      await expectLater(
        restoreKeptCopy(p.join(root.path, 'Zelda.srm.neosync.bak')),
        throwsA(isA<FileSystemException>()),
      );
      expect(save.readAsBytesSync(), [1]);
      expect(root.listSync(), hasLength(1));
    });

    // Someone else who can write to a shared save folder could plant links.
    test('a link planted at the replaced name is never followed', () async {
      if (Platform.isWindows) return;
      write('Zelda.srm', [1]);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      final outside = await Directory.systemTemp.createTemp('kept_outside_');
      addTearDown(() => outside.delete(recursive: true));
      final target = File(p.join(outside.path, 'planted'));
      final at = DateTime.utc(2026, 11, 10);
      final planted = replacedCopyPath(p.join(root.path, 'Zelda.srm'), at);
      Link(planted).createSync(target.path); // dangling: exists() says false

      final result = await restoreKeptCopy(copy.path, now: at);

      expect(target.existsSync(), isFalse);
      expect(result.replacedCopyPath, isNot(planted));
      expect(File(result.replacedCopyPath!).readAsBytesSync(), [1]);
    });

    test('a copy that is a link is not restored', () async {
      if (Platform.isWindows) return;
      final save = write('Zelda.srm', [1]);
      final outside = await Directory.systemTemp.createTemp('kept_outside_');
      addTearDown(() => outside.delete(recursive: true));
      final elsewhere = File(p.join(outside.path, 'other'))
        ..writeAsBytesSync([9]);
      final link = Link(p.join(root.path, 'Zelda.srm.neosync.bak'))
        ..createSync(elsewhere.path);
      await expectLater(
        restoreKeptCopy(link.path),
        throwsA(isA<ArgumentError>()),
      );
      expect(save.readAsBytesSync(), [1]);
    });

    test('a save that is a link is not restored over', () async {
      if (Platform.isWindows) return;
      final outside = await Directory.systemTemp.createTemp('kept_outside_');
      addTearDown(() => outside.delete(recursive: true));
      final elsewhere = File(p.join(outside.path, 'other'))
        ..writeAsBytesSync([9]);
      Link(p.join(root.path, 'Zelda.srm')).createSync(elsewhere.path);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      await expectLater(
        restoreKeptCopy(copy.path),
        throwsA(isA<ArgumentError>()),
      );
      expect(elsewhere.readAsBytesSync(), [9]);
      expect(root.listSync(), hasLength(2), reason: 'no replaced copy');
    });

    test('a folder that refuses new files fails at once, changing '
        'nothing', () async {
      if (Platform.isWindows) return;
      final save = write('Zelda.srm', [1]);
      final copy = write('Zelda.srm.neosync.bak', [2]);
      final at = DateTime.utc(2026, 11, 10);
      await Process.run('chmod', ['555', root.path]);
      addTearDown(() => Process.run('chmod', ['755', root.path]));
      await expectLater(
        restoreKeptCopy(copy.path, now: at),
        throwsA(
          isA<FileSystemException>().having(
            (e) => e.path,
            'path',
            replacedCopyPath(save.path, at),
          ),
        ),
      );
      expect(save.readAsBytesSync(), [1]);
      expect(root.listSync(), hasLength(2));
    });

    test('only a kept copy can be restored', () async {
      final other = write('Zelda.srm', [1]);
      await expectLater(
        restoreKeptCopy(other.path),
        throwsA(isA<ArgumentError>()),
      );
    });
  });

  // Copies piled up: one per conflict, per restore, per download, some holding
  // the save's own bytes or another copy's.
  group('RomM\'s slot for a memory card', () {
    late Directory root;
    late File card;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_slot_');
      card = File(p.join(root.path, 'Mcd001.ps2'))..writeAsStringSync('CARD');
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    test('is written beside the card first, and becomes the slot only when '
        'committed', () async {
      final staged = await stageRommLocalSlot(card.path);
      expect(staged, rommLocalSlotStagingPath(card.path));
      expect(isKeptCopyPath(staged), isTrue, reason: 'never synced as a save');
      expect(parseKeptCopyPath(staged), isNull, reason: 'never listed');
      expect(File(rommLocalSlotPath(card.path)).existsSync(), isFalse);

      final slot = await commitRommLocalSlot(card.path, staged);
      expect(slot, rommLocalSlotPath(card.path));
      expect(File(slot).readAsStringSync(), 'CARD');
      expect(File(staged).existsSync(), isFalse);
    });

    test('the slot stays as it was until the next copy is committed', () async {
      final slot = await commitRommLocalSlot(
        card.path,
        await stageRommLocalSlot(card.path),
      );

      final staged = await stageRommLocalSlot(
        card.path,
        bytes: 'NEXT'.codeUnits,
      );
      expect(File(slot).readAsStringSync(), 'CARD');

      await commitRommLocalSlot(card.path, staged);
      expect(File(slot).readAsStringSync(), 'NEXT');
      expect(root.listSync(), hasLength(2));
    });

    test('a link at the slot is replaced, never written through', () async {
      final target = File(p.join(root.path, 'elsewhere'))
        ..writeAsStringSync('UNTOUCHED');
      Link(rommLocalSlotPath(card.path)).createSync(target.path);

      final slot = await commitRommLocalSlot(
        card.path,
        await stageRommLocalSlot(card.path),
      );

      expect(target.readAsStringSync(), 'UNTOUCHED');
      expect(
        FileSystemEntity.typeSync(slot, followLinks: false),
        FileSystemEntityType.file,
      );
      expect(File(slot).readAsStringSync(), 'CARD');
    }, skip: Platform.isWindows ? 'links need privileges on Windows' : false);

    test('a folder at the slot: the copy is kept as a dated copy', () async {
      Directory(rommLocalSlotPath(card.path)).createSync();

      final kept = await commitRommLocalSlot(
        card.path,
        await stageRommLocalSlot(card.path),
      );

      expect(
        parseKeptCopyPath(kept)?.source,
        KeptCopySource.rommBeforeDownload,
      );
      expect(parseKeptCopyPath(kept)?.stampedAt, isNotNull);
      expect(File(kept).readAsStringSync(), 'CARD');
      expect(File(rommLocalSlotStagingPath(card.path)).existsSync(), isFalse);
    });

    test('a link at the staging name is never written through', () async {
      final target = File(p.join(root.path, 'elsewhere'))
        ..writeAsStringSync('UNTOUCHED');
      Link(rommLocalSlotStagingPath(card.path)).createSync(target.path);

      await expectLater(
        stageRommLocalSlot(card.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(target.readAsStringSync(), 'UNTOUCHED');
    }, skip: Platform.isWindows ? 'links need privileges on Windows' : false);
  });

  group('tidying the copies of a save', () {
    late Directory root;
    final allSources = KeptCopySource.values.toSet();

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_tidy_');
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    File write(String name, List<int> bytes, {DateTime? modified}) {
      final file = File(p.join(root.path, name));
      file.writeAsBytesSync(bytes);
      if (modified != null) file.setLastModifiedSync(modified);
      return file;
    }

    List<String> names() =>
        root.listSync().map((e) => p.basename(e.path)).toList()..sort();

    String replaced(DateTime at) =>
        p.basename(replacedCopyPath(p.join(root.path, 'Zelda.srm'), at));

    Future<List<String>> tidy(
      String savePath, {
      Set<KeptCopySource>? sources,
      Set<String> justKept = const {},
    }) => tidyKeptCopies(
      savePath,
      sources: sources ?? allSources,
      justKept: justKept,
    );

    final earlier = DateTime.utc(2026, 11, 1);
    final later = DateTime.utc(2026, 11, 2);

    test('a copy holding the save\'s bytes goes once the save was written '
        'after it', () async {
      final save = write('Zelda.srm', [1], modified: later);
      write('Zelda.srm.neosync.bak', [1], modified: earlier);
      write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [2]);

      await tidy(save.path);

      expect(names(), [
        'Zelda.srm',
        'Zelda.srm.romm-conflict-2026-06-01_00-00-00',
      ]);
    });

    // A download or a restore keeps the save as a copy first, then writes
    // over the save: until then, the copy holds the save's bytes.
    test('a copy written after the save stays, though it holds the save\'s '
        'bytes', () async {
      final save = write('Zelda.srm', [1], modified: earlier);
      final kept = write('Zelda.srm.neosync.bak', [1], modified: later);
      final restoring = write(replaced(later), [1], modified: later);

      await tidy(save.path);

      expect(kept.existsSync() || restoring.existsSync(), isTrue);
      expect(names(), hasLength(2), reason: 'one of the two identical goes');
    });

    // "Newest" means kept most recently (the file's own time): the time in a
    // copy's name can be far older, as for a cloud copy of an old save.
    test('of copies holding the same bytes, the newest stays', () async {
      final save = write('Zelda.srm', [1]);
      final older = DateTime.utc(2026, 11, 12, 11, 7, 7);
      final newer = DateTime.utc(2026, 11, 12, 11, 19, 39);
      write(
        p.basename(
          cloudCopyBackupPath(
            save.path,
            modifiedAt: older.millisecondsSinceEpoch,
          ),
        ),
        [2],
        modified: older,
      );
      write(replaced(newer), [2], modified: newer);

      await tidy(save.path);

      expect(names(), ['Zelda.srm', replaced(newer)]);
    });

    test('at most three copies stay, the newest', () async {
      final save = write('Zelda.srm', [0]);
      for (var i = 1; i <= 5; i++) {
        final at = DateTime.utc(2026, 11, i);
        write(replaced(at), [i], modified: at);
      }

      await tidy(save.path);

      expect(names(), [
        'Zelda.srm',
        replaced(DateTime.utc(2026, 11, 3)),
        replaced(DateTime.utc(2026, 11, 4)),
        replaced(DateTime.utc(2026, 11, 5)),
      ]);
      expect(maxKeptCopiesPerSave, 3);
    });

    test('RomM\'s slot for a card is not counted, so routine downloads push '
        'no dated copy out', () async {
      final card = write('Mcd001.ps2', [0]);
      final dated = [
        for (var i = 1; i <= 3; i++)
          write(
            p.basename(rommLocalCopyPath(card.path, DateTime(2026, 11, i, 12))),
            [i],
            modified: DateTime.utc(2026, 11, i),
          ),
      ];
      final slot = write(p.basename(rommLocalSlotPath(card.path)), [
        9,
      ], modified: DateTime.utc(2026, 11, 9));

      await tidy(card.path, justKept: {slot.path});

      for (final copy in [...dated, slot]) {
        expect(copy.existsSync(), isTrue, reason: copy.path);
      }
    });

    test('a memory card\'s first-sync copy is never one too many', () async {
      final card = write('Mcd001.ps2', [0]);
      final first = write('Mcd001.ps2.romm-first-2026-11-01_12-00-00', [
        1,
      ], modified: DateTime.utc(2026, 11, 1));
      final dated = [
        for (var i = 2; i <= 6; i++)
          write(
            p.basename(rommLocalCopyPath(card.path, DateTime(2026, 11, i, 12))),
            [i],
            modified: DateTime.utc(2026, 11, i),
          ),
      ];

      await tidy(card.path);

      expect(first.existsSync(), isTrue);
      expect(
        dated.where((f) => f.existsSync()),
        hasLength(maxKeptCopiesPerSave),
      );
    });

    // NEO-283: the copy a sync with no record here keeps may be the only
    // copy of everything this device saved.
    for (final (provider, sources, dated) in [
      (
        'NeoSync',
        neoSyncKeptCopySources,
        (String save, DateTime at) => localCopyPath(save, at),
      ),
      (
        'RomM',
        rommKeptCopySources,
        (String save, DateTime at) => rommLocalCopyPath(save, at),
      ),
    ]) {
      test('$provider: a first-sync copy is never one too many', () async {
        final card = write('Mcd001.ps2', [0]);
        final first = write(
          p.basename(firstSyncCopyPath(card.path, DateTime.utc(2026, 11, 1))),
          [1],
          modified: DateTime.utc(2026, 11, 1),
        );
        final copies = [
          for (var i = 2; i <= 6; i++)
            write(p.basename(dated(card.path, DateTime(2026, 11, i, 12))), [
              i,
            ], modified: DateTime.utc(2026, 11, i)),
        ];

        await tidy(card.path, sources: sources);

        expect(first.existsSync(), isTrue);
        expect(
          copies.where((f) => f.existsSync()),
          hasLength(maxKeptCopiesPerSave),
        );
      });
    }

    test('both providers look at first-sync copies', () {
      expect(neoSyncKeptCopySources, contains(KeptCopySource.firstSync));
      expect(rommKeptCopySources, contains(KeptCopySource.firstSync));
    });

    test('a first-sync copy holding the same bytes as a newer copy goes, as '
        'any duplicate does', () async {
      final card = write('Mcd001.ps2', [0]);
      final first = write(
        p.basename(firstSyncCopyPath(card.path, DateTime.utc(2026, 11, 1))),
        [7],
        modified: DateTime.utc(2026, 11, 1),
      );
      final newer = write(
        p.basename(localCopyPath(card.path, DateTime.utc(2026, 11, 2))),
        [7],
        modified: DateTime.utc(2026, 11, 2),
      );

      await tidy(card.path);

      expect(first.existsSync(), isFalse);
      expect(newer.existsSync(), isTrue);
    });

    test('a first-sync copy goes once the save, written after it, holds its '
        'bytes', () async {
      final card = write('Mcd001.ps2', [7], modified: later);
      final first = write(p.basename(firstSyncCopyPath(card.path, earlier)), [
        7,
      ], modified: earlier);

      await tidy(card.path);

      expect(first.existsSync(), isFalse);
    });

    test('when RomM\'s slot holds the same bytes as a dated copy, the slot '
        'goes', () async {
      final card = write('Mcd001.ps2', [0]);
      final dated = write(
        p.basename(rommLocalCopyPath(card.path, DateTime(2026, 11, 1, 12))),
        [7],
        modified: DateTime.utc(2026, 11, 1),
      );
      final slot = write(p.basename(rommLocalSlotPath(card.path)), [
        7,
      ], modified: DateTime.utc(2026, 11, 9));

      await tidy(card.path, justKept: {slot.path});

      expect(dated.existsSync(), isTrue);
      expect(slot.existsSync(), isFalse);
    });

    test('a copy kept recently stays, however old the save it holds', () async {
      final save = write('Zelda.srm', [0]);
      for (var i = 1; i <= 3; i++) {
        final at = DateTime.utc(2026, 11, i);
        write(replaced(at), [i], modified: at);
      }
      // A cloud copy of a save made long ago, kept just now.
      final cloud = write(
        p.basename(
          cloudCopyBackupPath(
            save.path,
            modifiedAt: DateTime.utc(2020).millisecondsSinceEpoch,
          ),
        ),
        [9],
        modified: DateTime.utc(2026, 11, 12),
      );

      await tidy(save.path);

      expect(cloud.existsSync(), isTrue);
      expect(names(), hasLength(4));
    });

    // A clock that is behind, or a copy that kept its source's file time,
    // would rank a copy just written as the oldest.
    test('a copy the caller just kept stays, whatever its file time', () async {
      final save = write('Zelda.srm', [0]);
      for (var i = 1; i <= 3; i++) {
        final at = DateTime.utc(2026, 11, i);
        write(replaced(at), [i], modified: at);
      }
      final conflict = write('Zelda.srm.romm-conflict-2000-01-01_00-00-00', [
        9,
      ], modified: DateTime.utc(2000));

      await tidy(save.path, justKept: {conflict.path});

      expect(conflict.existsSync(), isTrue);
      expect(names(), [
        'Zelda.srm',
        replaced(DateTime.utc(2026, 11, 2)),
        replaced(DateTime.utc(2026, 11, 3)),
        'Zelda.srm.romm-conflict-2000-01-01_00-00-00',
      ]);
    });

    // One slot, overwritten by each download: it can't pile up.
    test('the before-download copy is not counted', () async {
      final save = write('Zelda.srm', [0]);
      write('Zelda.srm.neosync.bak', [8], modified: DateTime.utc(2026, 1, 1));
      for (var i = 1; i <= 3; i++) {
        final at = DateTime.utc(2026, 11, i);
        write(replaced(at), [i], modified: at);
      }

      await tidy(save.path);

      expect(names(), hasLength(5));
    });

    test('only copies from the sources given are looked at', () async {
      final save = write('Zelda.srm', [0], modified: later);
      // RomM's copies: one holds the save's bytes, and four are over the cap.
      write('Zelda.srm.romm-conflict-2026-01-01_00-00-00', [
        0,
      ], modified: earlier);
      for (var i = 1; i <= 4; i++) {
        write('Zelda.srm.romm-conflict-2026-02-0${i}_00-00-00', [i]);
      }

      final removed = await tidy(save.path, sources: neoSyncKeptCopySources);

      expect(removed, isEmpty);
      expect(names(), hasLength(6));
    });

    test('copies of other saves are left alone', () async {
      final save = write('Zelda.srm', [1], modified: later);
      write('Zelda II.srm', [1], modified: later);
      write('Zelda II.srm.neosync.bak', [1], modified: earlier);

      await tidy(save.path);

      expect(names(), [
        'Zelda II.srm',
        'Zelda II.srm.neosync.bak',
        'Zelda.srm',
      ]);
    });

    test(
      'without a save, identical copies still go and the cap holds',
      () async {
        write('Zelda.srm.neosync.bak', [1], modified: DateTime.utc(2026, 1, 1));
        write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [
          1,
        ], modified: DateTime.utc(2026, 6, 1));

        await tidy(p.join(root.path, 'Zelda.srm'));

        expect(names(), ['Zelda.srm.romm-conflict-2026-06-01_00-00-00']);
      },
    );

    test('copies already listed are not listed again', () async {
      final save = write('Zelda.srm', [1], modified: later);
      final listed = write('Zelda.srm.neosync.bak', [1], modified: earlier);
      final unlisted = write('Zelda.srm.romm-conflict-2026-06-01_00-00-00', [
        1,
      ], modified: earlier);

      final removed = await tidyKeptCopies(
        save.path,
        sources: allSources,
        copyPaths: [listed.path],
      );

      expect(removed, [listed.path]);
      expect(unlisted.existsSync(), isTrue);
    });

    test('a link is never removed', () async {
      if (Platform.isWindows) return;
      final save = write('Zelda.srm', [1], modified: later);
      final outside = await Directory.systemTemp.createTemp('kept_outside_');
      addTearDown(() => outside.delete(recursive: true));
      final elsewhere = File(p.join(outside.path, 'other'))
        ..writeAsBytesSync([1])
        ..setLastModifiedSync(earlier);
      final link = Link(p.join(root.path, 'Zelda.srm.neosync.bak'))
        ..createSync(elsewhere.path);

      await tidy(save.path);
      expect(
        await tidyKeptCopies(
          save.path,
          sources: allSources,
          copyPaths: [link.path],
        ),
        isEmpty,
      );

      expect(names(), ['Zelda.srm', 'Zelda.srm.neosync.bak']);
      expect(elsewhere.readAsBytesSync(), [1]);
    });
  });

  group('deleting a copy', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_delete_');
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    test('removes the copy and nothing else', () async {
      final save = File(p.join(root.path, 'Zelda.srm'))..writeAsBytesSync([1]);
      final copy = File(p.join(root.path, 'Zelda.srm.neosync.bak'))
        ..writeAsBytesSync([2]);
      await deleteKeptCopy(copy.path);
      expect(copy.existsSync(), isFalse);
      expect(save.existsSync(), isTrue);
    });

    test('never deletes a save', () async {
      final save = File(p.join(root.path, 'Zelda.srm'))..writeAsBytesSync([1]);
      await expectLater(
        deleteKeptCopy(save.path),
        throwsA(isA<ArgumentError>()),
      );
      expect(save.existsSync(), isTrue);
    });
  });

  // NEO-243: when the cloud's copy turned out newer, this device's save was
  // kept only in the single before-download slot, which the next download
  // overwrites. It is now kept as its own, dated copy.
  group('this device\'s save, kept before a newer cloud copy replaces it', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_local_');
    });

    tearDown(() async {
      await root.delete(recursive: true);
    });

    test('is named with the time it was kept, and read back as a '
        'before-download copy with that time', () {
      final at = DateTime.utc(2026, 11, 12, 11, 7, 5);
      final copy = localCopyPath('/saves/Zelda.srm', at);
      expect(p.basename(copy), 'Zelda.srm.local-20261112-110705.neosync.bak');
      final name = parseKeptCopyPath(copy)!;
      expect(name.savePath, '/saves/Zelda.srm');
      expect(name.source, KeptCopySource.beforeDownload);
      expect(name.stampedAt, at);
      final second = parseKeptCopyPath(
        localCopyPath('/saves/Zelda.srm', at, attempt: 2),
      )!;
      expect(second.savePath, '/saves/Zelda.srm');
      expect(second.stampedAt, at);
      // The single slot keeps no time.
      expect(
        parseKeptCopyPath('/saves/Zelda.srm.neosync.bak')!.stampedAt,
        isNull,
      );
    });

    test('holds the save\'s bytes, and never writes over a copy already '
        'there', () async {
      final save = File(p.join(root.path, 'Zelda.srm'))
        ..writeAsBytesSync([1, 2, 3]);
      final at = DateTime.utc(2026, 11, 12, 11, 7, 5);
      final first = await keepLocalCopy(save.path, now: at);
      final second = await keepLocalCopy(save.path, now: at);
      expect(first, isNot(second));
      expect(File(first).readAsBytesSync(), [1, 2, 3]);
      expect(File(second).readAsBytesSync(), [1, 2, 3]);
      expect(p.basename(second), endsWith('-2.neosync.bak'));
    });

    test(
      'passes over a name taken by a link, never writing through it',
      () async {
        if (Platform.isWindows) return;
        final save = File(p.join(root.path, 'Zelda.srm'))
          ..writeAsBytesSync([1, 2, 3]);
        final outside = await Directory.systemTemp.createTemp('kept_outside_');
        addTearDown(() => outside.delete(recursive: true));
        final target = File(p.join(outside.path, 'target'))
          ..writeAsBytesSync([7]);
        final at = DateTime.utc(2026, 11, 12, 11, 7, 5);
        Link(localCopyPath(save.path, at)).createSync(target.path);

        final kept = await keepLocalCopy(save.path, now: at);

        expect(kept, localCopyPath(save.path, at, attempt: 2));
        expect(File(kept).readAsBytesSync(), [1, 2, 3]);
        expect(target.readAsBytesSync(), [7]);
      },
    );

    test('keeps the bytes it is given, as read for the upload', () async {
      final save = File(p.join(root.path, 'Zelda.srm'))
        ..writeAsBytesSync([1, 2, 3]);
      final kept = await keepLocalCopy(save.path, bytes: const [4, 5]);
      expect(File(kept).readAsBytesSync(), [4, 5]);
    });

    test('fails, leaving nothing, when it can\'t be written', () async {
      if (Platform.isWindows) return;
      final save = File(p.join(root.path, 'Zelda.srm'))
        ..writeAsBytesSync([1, 2, 3]);
      await Process.run('chmod', ['555', root.path]);
      addTearDown(() => Process.run('chmod', ['755', root.path]));
      await expectLater(
        keepLocalCopy(save.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(root.listSync().map((e) => p.basename(e.path)), ['Zelda.srm']);
    });

    test(
      'counts towards the copies a save keeps; the single slot doesn\'t',
      () async {
        final save = File(p.join(root.path, 'Zelda.srm'))
          ..writeAsBytesSync([0]);
        File('${save.path}.neosync.bak')
          ..writeAsBytesSync([9])
          ..setLastModifiedSync(DateTime.utc(2026, 1, 1));
        for (var day = 1; day <= 4; day++) {
          final at = DateTime.utc(2026, 11, day);
          File(localCopyPath(save.path, at))
            ..writeAsBytesSync([day])
            ..setLastModifiedSync(at);
        }

        await tidyKeptCopies(save.path, sources: neoSyncKeptCopySources);

        final left = root.listSync().map((e) => p.basename(e.path)).toList()
          ..sort();
        expect(left, [
          'Zelda.srm',
          'Zelda.srm.local-20261102-000000.neosync.bak',
          'Zelda.srm.local-20261103-000000.neosync.bak',
          'Zelda.srm.local-20261104-000000.neosync.bak',
          'Zelda.srm.neosync.bak',
        ]);
      },
    );
  });

  // NEO-283: kept when a sync with no record of the save here took the
  // cloud's or server's copy over it, under one name for both providers.
  group('this device\'s save, kept by its first sync', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_first_');
    });

    tearDown(() async {
      if (!Platform.isWindows) {
        await Process.run('chmod', ['-R', 'u+w', root.path]);
      }
      await root.delete(recursive: true);
    });

    test('is named with the time it was kept', () async {
      final save = File(p.join(root.path, 'Mcd001.ps2'))
        ..writeAsBytesSync([1, 2, 3]);
      final at = DateTime.utc(2026, 11, 23, 12, 30, 5);

      final kept = await keepFirstSyncCopy(save.path, now: at);

      expect(kept, firstSyncCopyPath(save.path, at));
      expect(File(kept).readAsBytesSync(), [1, 2, 3]);
      expect(parseKeptCopyPath(kept)!.firstSync, isTrue);
    });

    test('holds the save\'s bytes, and never writes over a copy already '
        'there', () async {
      final save = File(p.join(root.path, 'Mcd001.ps2'))
        ..writeAsBytesSync([1, 2, 3]);
      final at = DateTime.utc(2026, 11, 23, 12, 30, 5);
      final first = await keepFirstSyncCopy(save.path, now: at);
      final second = await keepFirstSyncCopy(save.path, now: at);
      expect(first, isNot(second));
      expect(second, firstSyncCopyPath(save.path, at, attempt: 2));
      expect(File(first).readAsBytesSync(), [1, 2, 3]);
      expect(File(second).readAsBytesSync(), [1, 2, 3]);
    });

    test(
      'passes over a name taken by a link, never writing through it',
      () async {
        if (Platform.isWindows) return;
        final save = File(p.join(root.path, 'Mcd001.ps2'))
          ..writeAsBytesSync([1, 2, 3]);
        final outside = await Directory.systemTemp.createTemp('kept_outside_');
        addTearDown(() => outside.delete(recursive: true));
        final target = File(p.join(outside.path, 'target'))
          ..writeAsBytesSync([7]);
        final at = DateTime.utc(2026, 11, 23, 12, 30, 5);
        Link(firstSyncCopyPath(save.path, at)).createSync(target.path);

        final kept = await keepFirstSyncCopy(save.path, now: at);

        expect(kept, firstSyncCopyPath(save.path, at, attempt: 2));
        expect(File(kept).readAsBytesSync(), [1, 2, 3]);
        expect(target.readAsBytesSync(), [7]);
      },
    );

    test('keeps the bytes it is given', () async {
      final save = File(p.join(root.path, 'Mcd001.ps2'))
        ..writeAsBytesSync([1, 2, 3]);
      final kept = await keepFirstSyncCopy(save.path, bytes: const [4, 5]);
      expect(File(kept).readAsBytesSync(), [4, 5]);
    });

    test('fails, leaving nothing, when it can\'t be written', () async {
      if (Platform.isWindows) return;
      final save = File(p.join(root.path, 'Mcd001.ps2'))
        ..writeAsBytesSync([1, 2, 3]);
      await Process.run('chmod', ['555', root.path]);
      await expectLater(
        keepFirstSyncCopy(save.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(root.listSync().map((e) => p.basename(e.path)), ['Mcd001.ps2']);
    });
  });

  group('RomM: this device\'s save, kept before a download replaces it', () {
    late Directory root;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('kept_romm_local_');
    });

    tearDown(() async {
      if (!Platform.isWindows) {
        await Process.run('chmod', ['-R', 'u+w', root.path]);
      }
      await root.delete(recursive: true);
    });

    test('is named with the local time it was kept, as RomM\'s conflict '
        'copies are, and read back as RomM\'s before-download copy', () {
      final at = DateTime(2026, 11, 12, 11, 7, 5);
      final copy = rommLocalCopyPath('/saves/Zelda.srm', at);
      expect(p.basename(copy), 'Zelda.srm.romm-local-2026-11-12_11-07-05');
      expect(isKeptCopyPath(copy), isTrue);
      final name = parseKeptCopyPath(copy)!;
      expect(name.savePath, '/saves/Zelda.srm');
      expect(name.source, KeptCopySource.rommBeforeDownload);
      expect(name.stampedAt, at);
      final second = parseKeptCopyPath(
        rommLocalCopyPath('/saves/Zelda.srm', at, attempt: 2),
      )!;
      expect(
        p.basename(rommLocalCopyPath('/saves/Zelda.srm', at, attempt: 2)),
        'Zelda.srm.romm-local-2026-11-12_11-07-05-2',
      );
      expect(second.savePath, '/saves/Zelda.srm');
      expect(second.stampedAt, at);
    });

    test('holds the save\'s bytes, and never writes over a copy already '
        'there', () async {
      final save = File(p.join(root.path, 'Zelda.srm'))
        ..writeAsBytesSync([1, 2, 3]);
      final at = DateTime(2026, 11, 12, 11, 7, 5);
      final first = await keepRommLocalCopy(save.path, now: at);
      final second = await keepRommLocalCopy(save.path, now: at);
      expect(first, rommLocalCopyPath(save.path, at));
      expect(second, rommLocalCopyPath(save.path, at, attempt: 2));
      expect(File(first).readAsBytesSync(), [1, 2, 3]);
      expect(File(second).readAsBytesSync(), [1, 2, 3]);
    });

    test(
      'passes over a name taken by a link, never writing through it',
      () async {
        if (Platform.isWindows) return;
        final save = File(p.join(root.path, 'Zelda.srm'))
          ..writeAsBytesSync([1, 2, 3]);
        final outside = await Directory.systemTemp.createTemp('kept_outside_');
        addTearDown(() => outside.delete(recursive: true));
        final target = File(p.join(outside.path, 'target'))
          ..writeAsBytesSync([7]);
        final at = DateTime(2026, 11, 12, 11, 7, 5);
        Link(rommLocalCopyPath(save.path, at)).createSync(target.path);

        final kept = await keepRommLocalCopy(save.path, now: at);

        expect(kept, rommLocalCopyPath(save.path, at, attempt: 2));
        expect(File(kept).readAsBytesSync(), [1, 2, 3]);
        expect(target.readAsBytesSync(), [7]);
      },
    );

    test('fails, leaving nothing, when it can\'t be written', () async {
      if (Platform.isWindows) return;
      final save = File(p.join(root.path, 'Zelda.srm'))
        ..writeAsBytesSync([1, 2, 3]);
      await Process.run('chmod', ['555', root.path]);
      await expectLater(
        keepRommLocalCopy(save.path),
        throwsA(isA<FileSystemException>()),
      );
      expect(root.listSync().map((e) => p.basename(e.path)), ['Zelda.srm']);
    });

    test('is listed and tidied with RomM\'s copies, never with NeoSync\'s, '
        'whose copies RomM leaves alone', () async {
      expect(rommKeptCopySources, contains(KeptCopySource.rommBeforeDownload));
      expect(
        neoSyncKeptCopySources,
        isNot(contains(KeptCopySource.rommBeforeDownload)),
      );
      expect(
        rommKeptCopySources,
        isNot(contains(KeptCopySource.beforeDownload)),
      );

      final save = File(p.join(root.path, 'Zelda.srm'))..writeAsBytesSync([0]);
      final neoSyncCopy = File(
        localCopyPath(save.path, DateTime.utc(2026, 1, 1)),
      )..writeAsBytesSync([9]);
      for (var day = 1; day <= 4; day++) {
        final at = DateTime(2026, 11, day, 12);
        File(rommLocalCopyPath(save.path, at))
          ..writeAsBytesSync([day])
          ..setLastModifiedSync(at);
      }

      await tidyKeptCopies(save.path, sources: rommKeptCopySources);

      final left = root.listSync().map((e) => p.basename(e.path)).toList()
        ..sort();
      expect(left, [
        'Zelda.srm',
        'Zelda.srm.local-20260101-000000.neosync.bak',
        'Zelda.srm.romm-local-2026-11-02_12-00-00',
        'Zelda.srm.romm-local-2026-11-03_12-00-00',
        'Zelda.srm.romm-local-2026-11-04_12-00-00',
      ]);
      expect(neoSyncCopy.existsSync(), isTrue);
    });
  });

  // NEO-285: a launch of a game that may still be open in an
  // emulator keeps the server's copy. One per save, and never at the cost of
  // a conflict copy or a copy of this device's save.
  group('a launch copy', () {
    late Directory root;
    late String save;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('launch_copy_');
      save = p.join(root.path, 'Zelda.srm');
      File(save).writeAsBytesSync([0]);
    });

    tearDown(() => root.delete(recursive: true));

    test('reads as the kind of copy each provider keeps from the server', () {
      final neoSync = parseKeptCopyPath(neoSyncLaunchCopyPath(save))!;
      expect(neoSync.source, KeptCopySource.otherDevice);
      expect(neoSync.launch, isTrue);
      expect(neoSync.savePath, save);
      final romm = parseKeptCopyPath(rommLaunchCopyPath(save))!;
      expect(romm.source, KeptCopySource.serverConflict);
      expect(romm.launch, isTrue);
      final dated = parseKeptCopyPath(
        '$save.romm-conflict-2026-11-06_18-32-44',
      );
      expect(dated!.launch, isFalse);
    });

    test('the next one replaces it', () async {
      final copy = rommLaunchCopyPath(save);
      expect(await writeLaunchCopy(copy, [1]), isTrue);
      expect(await writeLaunchCopy(copy, [2]), isTrue);
      expect(File(copy).readAsBytesSync(), [2]);
      expect(
        root.listSync().where((e) => isKeptCopyPath(e.path)),
        hasLength(1),
      );
    });

    test('a link at its name is left alone and not written through', () async {
      final target = File(p.join(root.path, 'elsewhere'))
        ..writeAsBytesSync([7]);
      final copy = neoSyncLaunchCopyPath(save);
      Link(copy).createSync(target.path);

      expect(await writeLaunchCopy(copy, [1]), isFalse);
      expect(target.readAsBytesSync(), [7]);
      expect(FileSystemEntity.isLinkSync(copy), isTrue);
    });

    test(
      'doesn\'t count towards the limit: three conflict copies stay',
      () async {
        for (var i = 1; i <= 3; i++) {
          File('$save.romm-conflict-2026-11-0${i}_10-00-00')
            ..writeAsBytesSync([10 + i])
            ..setLastModifiedSync(DateTime(2026, 11, i));
        }
        await writeLaunchCopy(rommLaunchCopyPath(save), [99]);

        final removed = await tidyKeptCopies(
          save,
          sources: rommKeptCopySources,
          justKept: {rommLaunchCopyPath(save)},
        );

        expect(removed, isEmpty);
      },
    );

    test('holding a conflict copy\'s bytes, it is the one that goes', () async {
      final conflict = File('$save.romm-conflict-2026-11-01_10-00-00')
        ..writeAsBytesSync([5])
        ..setLastModifiedSync(DateTime(2026, 11, 1));
      await writeLaunchCopy(rommLaunchCopyPath(save), [5]);

      final removed = await tidyKeptCopies(save, sources: rommKeptCopySources);

      expect(removed, [rommLaunchCopyPath(save)]);
      expect(conflict.existsSync(), isTrue);
    });
  });
}
