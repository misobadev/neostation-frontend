import 'dart:io';

import 'package:neostation/sync/engine/kept_copy_writer.dart';
import 'package:neostation/utils/cloud_copy_backup_name.dart';
import 'package:neostation/utils/kept_save_copy.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The engine keeps a copy before it replaces either side of a save. Each
/// must show in Save history under the right source, never be written
/// through a link, and never write over another copy.
void main() {
  late Directory root;
  late String save;
  final now = DateTime(2026, 12, 10, 14, 2, 3);
  final serverTime = DateTime.utc(2026, 12, 9, 21, 40, 5);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('kept_copy_writer');
    save = p.join(root.path, 'Zelda.srm');
    await File(save).writeAsBytes([1, 2, 3]);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  final writers = <String, KeptCopyWriter Function()>{
    'NeoSync': () => NeoSyncKeptCopyWriter(clock: () => now),
    'RomM': () => RommKeptCopyWriter(clock: () => now),
  };

  String written(KeepCopyResult result) => (result as CopyWritten).path;

  /// The names in the save's folder, the save's own left out.
  Set<String> names() => {
    for (final entity in root.listSync())
      if (entity.path != save) p.basename(entity.path),
  };

  /// Keeps every kind of copy [writer] keeps, and returns each one's path.
  Future<Map<String, String>> keepEach(KeptCopyWriter writer) async {
    final staged = written(await writer.stageBeforeDownloadCopy(save));
    return {
      'server': written(
        await writer.keepServerCopy(save, [
          7,
          7,
        ], copyTime: serverTime.millisecondsSinceEpoch),
      ),
      'device': written(await writer.keepDeviceCopy(save)),
      'first sync': written(await writer.keepFirstSyncCopy(save)),
      'launch': written(await writer.keepLaunchCopy(save, [8, 8])),
      'before download': await writer.commitBeforeDownloadCopy(save, staged),
    };
  }

  group('every copy is read back by Save history', () {
    final expected = <String, Map<String, (KeptCopySource, DateTime?, bool)>>{
      'NeoSync': {
        'server': (KeptCopySource.otherDevice, serverTime, false),
        'device': (KeptCopySource.beforeDownload, now.toUtc(), false),
        'first sync': (KeptCopySource.firstSync, now.toUtc(), false),
        'launch': (KeptCopySource.otherDevice, null, true),
        'before download': (KeptCopySource.beforeDownload, null, false),
      },
      'RomM': {
        'server': (KeptCopySource.serverConflict, now, false),
        'device': (KeptCopySource.rommBeforeDownload, now, false),
        'first sync': (KeptCopySource.firstSync, now.toUtc(), false),
        'launch': (KeptCopySource.serverConflict, null, true),
        'before download': (KeptCopySource.rommBeforeDownload, null, false),
      },
    };
    for (final MapEntry(key: provider, value: make) in writers.entries) {
      test('$provider: each kind, under its source', () async {
        final writer = make();
        final paths = await keepEach(writer);
        for (final MapEntry(key: kind, value: path) in paths.entries) {
          final (source, stamp, launch) = expected[provider]![kind]!;
          final name = parseKeptCopyPath(path);
          expect(name, isNotNull, reason: kind);
          expect(name!.savePath, save, reason: kind);
          expect(name.source, source, reason: kind);
          expect(name.stampedAt, stamp, reason: kind);
          expect(name.launch, launch, reason: kind);
          expect(name.firstSync, kind == 'first sync', reason: kind);
          expect(isKeptCopyPath(path), isTrue, reason: kind);
          expect(writer.sources, contains(source), reason: kind);
        }
        expect(await File(paths['server']!).readAsBytes(), [7, 7]);
        expect(await File(paths['device']!).readAsBytes(), [1, 2, 3]);
        expect(await File(paths['launch']!).readAsBytes(), [8, 8]);
        expect(await File(paths['before download']!).readAsBytes(), [1, 2, 3]);

        // Save history lists them all, beside the save.
        final groups = await keptCopiesBeside([save], sources: writer.sources);
        expect(
          groups.single.copies.map((c) => c.path),
          unorderedEquals(paths.values),
        );
      });
    }
  });

  group('a link at a copy\'s name is never written through', () {
    late File victim;

    setUp(() async {
      victim = File(p.join(root.path, 'victim.bin'));
      await victim.writeAsBytes([42]);
    });

    /// The first name each kind tries.
    final firstNames = <String, Map<String, String Function(String)>>{
      'NeoSync': {
        'server': (s) => '$s.cloud-20261209-214005.neosync.bak',
        'device': (s) => localCopyPath(s, now),
        'first sync': (s) => firstSyncCopyPath(s, now),
        'launch': neoSyncLaunchCopyPath,
        'before download': (s) => '$s$keptCopyEnding',
      },
      'RomM': {
        'server': (s) => rommConflictCopyPath(s, now),
        'device': (s) => rommLocalCopyPath(s, now),
        'first sync': (s) => firstSyncCopyPath(s, now),
        'launch': rommLaunchCopyPath,
        'before download': rommLocalSlotStagingPath,
      },
    };

    Future<KeepCopyResult> keep(KeptCopyWriter writer, String kind) =>
        switch (kind) {
          'server' => writer.keepServerCopy(save, [
            7,
            7,
          ], copyTime: serverTime.millisecondsSinceEpoch),
          'device' => writer.keepDeviceCopy(save),
          'first sync' => writer.keepFirstSyncCopy(save),
          'launch' => writer.keepLaunchCopy(save, [8, 8]),
          _ => writer.stageBeforeDownloadCopy(save),
        };

    for (final MapEntry(key: provider, value: make) in writers.entries) {
      for (final MapEntry(key: kind, value: nameOf)
          in firstNames[provider]!.entries) {
        for (final dangling in [false, true]) {
          test('$provider, $kind: a link to '
              '${dangling ? 'nowhere' : 'another file'}', () async {
            final target = dangling
                ? p.join(root.path, 'nowhere.bin')
                : victim.path;
            final link = Link(nameOf(save));
            await link.create(target);

            final result = await keep(make(), kind);

            expect(await victim.readAsBytes(), [42]);
            expect(
              File(p.join(root.path, 'nowhere.bin')).existsSync(),
              isFalse,
            );
            expect(
              FileSystemEntity.typeSync(link.path, followLinks: false),
              FileSystemEntityType.link,
            );
            if (result case CopyWritten(:final path)) {
              expect(path, isNot(link.path));
              expect(
                FileSystemEntity.typeSync(path, followLinks: false),
                FileSystemEntityType.file,
              );
            }
          });
        }
      }

      test(
        '$provider: the launch and before-download slots refuse a link',
        () async {
          final writer = make();
          await Link(
            provider == 'NeoSync'
                ? neoSyncLaunchCopyPath(save)
                : rommLaunchCopyPath(save),
          ).create(victim.path);
          expect(
            (await writer.keepLaunchCopy(save, [8]) as CopyNotWritten).reason,
            CopyRefusal.notAFile,
          );
          await Link(
            provider == 'NeoSync'
                ? '$save$keptCopyEnding'
                : rommLocalSlotStagingPath(save),
          ).create(victim.path);
          expect(
            await writer.stageBeforeDownloadCopy(save),
            isA<CopyNotWritten>(),
          );
          expect(await victim.readAsBytes(), [42]);
        },
      );
    }

    test('RomM: a link at the slot is replaced, not followed, when the copy '
        'goes in place', () async {
      final writer = RommKeptCopyWriter(clock: () => now);
      final slot = Link(rommLocalSlotPath(save));
      await slot.create(victim.path);
      final staged = written(await writer.stageBeforeDownloadCopy(save));
      final placed = await writer.commitBeforeDownloadCopy(save, staged);
      expect(placed, slot.path);
      expect(
        FileSystemEntity.typeSync(placed, followLinks: false),
        FileSystemEntityType.file,
      );
      expect(await File(placed).readAsBytes(), [1, 2, 3]);
      expect(await victim.readAsBytes(), [42]);
    });
  });

  group('when a copy\'s name is taken', () {
    test('NeoSync\'s server copy reuses a copy with the same bytes', () async {
      final writer = NeoSyncKeptCopyWriter(clock: () => now);
      final first = written(
        await writer.keepServerCopy(save, [
          7,
          7,
        ], copyTime: serverTime.millisecondsSinceEpoch),
      );
      final again = await writer.keepServerCopy(save, [
        7,
        7,
      ], copyTime: serverTime.millisecondsSinceEpoch);
      expect((again as CopyReused).path, first);
      expect(names(), {p.basename(first)});
    });

    test('NeoSync\'s server copy takes the checksum\'s name when the time\'s '
        'holds other bytes, then writes nothing, and never takes an attempt '
        'number', () async {
      final writer = NeoSyncKeptCopyWriter(clock: () => now);
      final timeName = cloudCopyBackupPath(
        save,
        modifiedAt: serverTime.millisecondsSinceEpoch,
      );
      await File(timeName).writeAsBytes([5]);

      final kept = written(
        await writer.keepServerCopy(save, [
          7,
          7,
        ], copyTime: serverTime.millisecondsSinceEpoch),
      );
      expect(kept, isNot(timeName));
      expect(parseKeptCopyPath(kept)!.source, KeptCopySource.otherDevice);
      expect(parseKeptCopyPath(kept)!.savePath, save);
      expect(await File(kept).readAsBytes(), [7, 7]);
      expect(await File(timeName).readAsBytes(), [5]);

      // The checksum's name now holds other bytes too.
      await File(kept).writeAsBytes([6]);
      final refused = await writer.keepServerCopy(save, [
        7,
        7,
      ], copyTime: serverTime.millisecondsSinceEpoch);
      expect((refused as CopyNotWritten).reason, CopyRefusal.nameTaken);
      expect(names(), {p.basename(timeName), p.basename(kept)});
      expect(await File(kept).readAsBytes(), [6]);
      for (final name in names()) {
        expect(parseKeptCopyPath(p.join(root.path, name))!.savePath, save);
      }
    });

    test(
      'NeoSync\'s server copy with no time takes the checksum\'s name',
      () async {
        final writer = NeoSyncKeptCopyWriter(clock: () => now);
        final kept = written(await writer.keepServerCopy(save, [7, 7]));
        expect(
          p.basename(kept),
          matches(r'^Zelda\.srm\.cloud-[0-9a-f]{12}\.neosync\.bak$'),
        );
        expect(parseKeptCopyPath(kept)!.source, KeptCopySource.otherDevice);
      },
    );

    test('RomM\'s server copy takes an attempt number, still read as a '
        'conflict copy', () async {
      final writer = RommKeptCopyWriter(clock: () => now);
      final first = written(await writer.keepServerCopy(save, [7]));
      final second = written(await writer.keepServerCopy(save, [8]));
      expect(second, '$first-2');
      expect(parseKeptCopyPath(second)!.source, KeptCopySource.serverConflict);
      expect(parseKeptCopyPath(second)!.savePath, save);
      expect(await File(first).readAsBytes(), [7]);
      expect(await File(second).readAsBytes(), [8]);
    });

    for (final MapEntry(key: provider, value: make) in writers.entries) {
      test('$provider: dated copies of this device\'s save take the next '
          'attempt', () async {
        final writer = make();
        final a = written(await writer.keepDeviceCopy(save));
        final b = written(await writer.keepDeviceCopy(save, bytes: [4]));
        final c = written(await writer.keepFirstSyncCopy(save));
        final d = written(await writer.keepFirstSyncCopy(save, bytes: [5]));
        expect({a, b, c, d}, hasLength(4));
        expect(await File(a).readAsBytes(), [1, 2, 3]);
        expect(await File(b).readAsBytes(), [4]);
        expect(await File(c).readAsBytes(), [1, 2, 3]);
        expect(await File(d).readAsBytes(), [5]);
        for (final path in [a, b, c, d]) {
          expect(parseKeptCopyPath(path)!.savePath, save);
        }
      });

      test('$provider: the launch copy replaces the last one', () async {
        final writer = make();
        final a = written(await writer.keepLaunchCopy(save, [7]));
        final b = written(await writer.keepLaunchCopy(save, [8]));
        expect(b, a);
        expect(await File(b).readAsBytes(), [8]);
      });

      test(
        '$provider: the before-download copy replaces the last one',
        () async {
          final writer = make();
          final staged = written(await writer.stageBeforeDownloadCopy(save));
          final first = await writer.commitBeforeDownloadCopy(save, staged);
          await File(save).writeAsBytes([4, 4]);
          final restaged = written(await writer.stageBeforeDownloadCopy(save));
          final second = await writer.commitBeforeDownloadCopy(save, restaged);
          expect(second, first);
          expect(await File(second).readAsBytes(), [4, 4]);
        },
      );
    }

    test(
      'RomM: a discarded before-download copy leaves the slot as it was',
      () async {
        final writer = RommKeptCopyWriter(clock: () => now);
        final staged = written(await writer.stageBeforeDownloadCopy(save));
        final slot = await writer.commitBeforeDownloadCopy(save, staged);
        await File(save).writeAsBytes([4, 4]);
        final again = written(await writer.stageBeforeDownloadCopy(save));
        await writer.discardBeforeDownloadCopy(save, again);
        expect(File(again).existsSync(), isFalse);
        expect(await File(slot).readAsBytes(), [1, 2, 3]);
        // Nothing but the staged copy is ever removed.
        await writer.discardBeforeDownloadCopy(save, slot);
        expect(File(slot).existsSync(), isTrue);
      },
    );
  });

  group('a name swapped after the create is left alone', () {
    late File victim;

    setUp(() async {
      victim = File(p.join(root.path, 'victim.bin'));
      await victim.writeAsBytes([42]);
    });

    test('a link swapped in is not written through', () async {
      final copy = p.join(
        root.path,
        'Zelda.srm.local-20261210-140203.neosync.bak',
      );
      await File(copy).create(exclusive: true);
      // Swapped for a link once created, before the fill.
      await File(copy).delete();
      await Link(copy).create(victim.path);
      await expectLater(
        fillCreatedCopy(copy, [1, 2, 3]),
        throwsA(isA<KeptCopySwapped>()),
      );
      expect(await victim.readAsBytes(), [42]);
      expect(
        FileSystemEntity.typeSync(copy, followLinks: false),
        FileSystemEntityType.link,
      );
    });

    test('a file with bytes swapped in is not written over', () async {
      final copy = p.join(root.path, 'Zelda.srm.romm-conflict-launch');
      await File(copy).writeAsBytes([5, 5]);
      await expectLater(
        fillCreatedCopy(copy, [1, 2, 3]),
        throwsA(isA<KeptCopySwapped>()),
      );
      expect(await File(copy).readAsBytes(), [5, 5]);
    });

    test('the empty file created is filled', () async {
      final copy = p.join(root.path, 'Zelda.srm.romm-conflict-launch');
      await File(copy).create(exclusive: true);
      await fillCreatedCopy(copy, [1, 2, 3]);
      expect(await File(copy).readAsBytes(), [1, 2, 3]);
    });
  });

  group('a save that is not a regular file is never read', () {
    late File victim;

    setUp(() async {
      victim = File(p.join(root.path, 'victim.bin'));
      await victim.writeAsBytes([42]);
      await File(save).delete();
    });

    for (final MapEntry(key: provider, value: make) in writers.entries) {
      for (final saveIs in ['a link', 'missing']) {
        test('$provider: the save is $saveIs', () async {
          if (saveIs == 'a link') await Link(save).create(victim.path);
          final writer = make();
          for (final keep in [
            () => writer.keepDeviceCopy(save),
            () => writer.keepFirstSyncCopy(save),
            () => writer.stageBeforeDownloadCopy(save),
          ]) {
            expect(
              ((await keep()) as CopyNotWritten).reason,
              CopyRefusal.saveNotAFile,
            );
          }
          expect(names(), {'victim.bin'});
        });
      }
    }
  });

  group('a slot whose name would read as something else is not written', () {
    test('NeoSync: a save named like a first-sync copy', () async {
      final odd = p.join(root.path, 'Zelda.srm.first-20261210-000000');
      await File(odd).writeAsBytes([1]);
      final writer = NeoSyncKeptCopyWriter(clock: () => now);
      expect(
        ((await writer.stageBeforeDownloadCopy(odd)) as CopyNotWritten).reason,
        CopyRefusal.nameMisread,
      );
      expect(File('$odd$keptCopyEnding').existsSync(), isFalse);
      // Its launch copy reads back as its own: written.
      expect(await writer.keepLaunchCopy(odd, [2]), isA<CopyWritten>());
    });

    test('RomM: a save named like a conflict copy', () async {
      final odd = p.join(root.path, 'Zelda.romm-conflict-x.srm');
      await File(odd).writeAsBytes([1]);
      final writer = RommKeptCopyWriter(clock: () => now);
      expect(
        ((await writer.stageBeforeDownloadCopy(odd)) as CopyNotWritten).reason,
        CopyRefusal.nameMisread,
      );
      expect(
        ((await writer.keepLaunchCopy(odd, [2])) as CopyNotWritten).reason,
        CopyRefusal.nameMisread,
      );
      expect(names(), {p.basename(odd)});
    });
  });

  group('only this save\'s staged copy is put in place', () {
    for (final MapEntry(key: provider, value: make) in writers.entries) {
      test(
        '$provider: another path is refused, and left where it is',
        () async {
          final writer = make();
          final other = p.join(root.path, 'Mario.srm.romm-local-last.new');
          await File(other).writeAsBytes([9]);
          await expectLater(
            writer.commitBeforeDownloadCopy(save, other),
            throwsArgumentError,
          );
          expect(await File(other).readAsBytes(), [9]);
          expect(names(), {p.basename(other)});
        },
      );
    }
  });

  group('the first-sync copy survives the tidy', () {
    for (final MapEntry(key: provider, value: _) in writers.entries) {
      test('$provider: kept first, it outlasts more than three dated '
          'copies', () async {
        var clock = DateTime(2026, 12, 1, 9);
        KeptCopyWriter writer() => provider == 'NeoSync'
            ? NeoSyncKeptCopyWriter(clock: () => clock)
            : RommKeptCopyWriter(clock: () => clock);

        final first = written(
          await writer().keepFirstSyncCopy(save, bytes: [100]),
        );
        await File(first).setLastModified(DateTime(2026, 1, 1));
        final dated = <String>[];
        for (var i = 0; i < 4; i++) {
          clock = clock.add(const Duration(hours: 1));
          final path = written(
            await writer().keepDeviceCopy(save, bytes: [i, i]),
          );
          await File(path).setLastModified(DateTime(2026, 2, 1 + i));
          dated.add(path);
        }

        final removed = await tidyKeptCopies(save, sources: writer().sources);

        expect(removed, [dated.first]);
        expect(File(first).existsSync(), isTrue);
      });
    }
  });
}
