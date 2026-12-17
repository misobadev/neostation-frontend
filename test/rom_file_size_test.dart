import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/services/game/rom_file_size.dart';
import 'package:neostation/utils/disc/gdi_sheet.dart';
import 'package:path/path.dart' as p;

/// The details card shows a ROM's size on disk, so anything that isn't a
/// readable, non-empty file must come back as "nothing to show" rather than
/// "0 B" or an error.
void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('rom_file_size');
  });

  tearDown(() async {
    RomFileSize.resetForTesting();
    await dir.delete(recursive: true);
  });

  test('a desktop ROM reports its size on disk', () async {
    final rom = File(p.join(dir.path, 'Game.zip'))
      ..writeAsBytesSync(List.filled(3000, 7));

    expect(await RomFileSize.of(rom.path, systemFolder: 'snes'), 3000);
  });

  test(
    'a folder game, an empty file and a missing path show nothing',
    () async {
      final folder = Directory(p.join(dir.path, 'BLUS30001'))..createSync();
      final empty = File(p.join(dir.path, 'Empty.iso'))..createSync();

      expect(await RomFileSize.of(folder.path, systemFolder: 'ps3'), isNull);
      expect(await RomFileSize.of(empty.path, systemFolder: 'psx'), isNull);
      expect(
        await RomFileSize.of(
          p.join(dir.path, 'Gone.sfc'),
          systemFolder: 'snes',
        ),
        isNull,
      );
      expect(await RomFileSize.of(null), isNull);
      expect(await RomFileSize.of(''), isNull);
    },
  );

  test('an installed Android app is never sized', () async {
    var asked = false;
    RomFileSize.sizeOf = (_) async {
      asked = true;
      return 1;
    };

    for (final folder in ['android', 'android_games']) {
      expect(
        await RomFileSize.of('com.android.chrome', systemFolder: folder),
        isNull,
      );
    }
    expect(asked, isFalse, reason: 'a package name is not a path');
  });

  test(
    'a SAF document is sized by the provider, not the file system',
    () async {
      const uri =
          'content://com.android.externalstorage.documents/tree/primary%3AROMs/'
          'document/primary%3AROMs%2Fsnes%2FGame.sfc';
      var directoryChecked = false;
      RomFileSize.isDirectory = (_) async {
        directoryChecked = true;
        return false;
      };
      RomFileSize.sizeOf = (path) async => path == uri ? 4194304 : 0;

      expect(await RomFileSize.of(uri, systemFolder: 'snes'), 4194304);
      expect(directoryChecked, isFalse);

      // A provider that reports no size (a folder document) shows nothing.
      RomFileSize.sizeOf = (_) async => 0;
      expect(await RomFileSize.of(uri, systemFolder: 'snes'), isNull);
    },
  );

  File write(String name, {int bytes = 0, String? text}) {
    final file = File(p.join(dir.path, name))
      ..parent.createSync(recursive: true);
    text != null
        ? file.writeAsStringSync(text)
        : file.writeAsBytesSync(List.filled(bytes, 1));
    return file;
  }

  test('a cue sheet counts itself and every binary it names', () async {
    const sheet =
        'FILE "Game (Track 1).bin" BINARY\r\n'
        '  TRACK 01 MODE2/2352\r\n'
        '    INDEX 01 00:00:00\r\n'
        'FILE "Game (Track 2).bin" BINARY\r\n'
        '  TRACK 02 AUDIO\r\n'
        '    INDEX 01 00:00:00\r\n';
    final cue = write('Game.cue', text: sheet);
    write('Game (Track 1).bin', bytes: 5000);
    write('Game (Track 2).bin', bytes: 700);

    expect(
      await RomFileSize.of(cue.path, systemFolder: 'psx'),
      utf8.encode(sheet).length + 5700,
    );
  });

  test(
    'an m3u counts its discs, and a disc that is a cue its tracks',
    () async {
      const playlist =
          '#EXTM3U\n.hidden/Game (Disc 1).cue\nGame (Disc 2).chd\n';
      const sheet = 'FILE "Game (Disc 1).bin" BINARY\n  TRACK 01 MODE2/2352\n';
      final m3u = write('Game.m3u', text: playlist);
      write('.hidden/Game (Disc 1).cue', text: sheet);
      write('.hidden/Game (Disc 1).bin', bytes: 9000);
      write('Game (Disc 2).chd', bytes: 4000);

      expect(
        await RomFileSize.of(m3u.path, systemFolder: 'psx'),
        playlist.length + sheet.length + 9000 + 4000,
      );
    },
  );

  test('a gdi counts its tracks, quoted names included', () async {
    const gdi =
        '3\n'
        '1 0 4 2352 track01.bin 0\n'
        '2 756 0 2352 "track 02.raw" 0\n'
        '3 45000 4 2352 track03.bin 0\n';
    final file = write('Game.gdi', text: gdi);
    write('track01.bin', bytes: 100);
    write('track 02.raw', bytes: 200);
    write('track03.bin', bytes: 300);

    expect(
      await RomFileSize.of(file.path, systemFolder: 'dc'),
      gdi.length + 600,
    );
  });

  test('a missing disc is left out, and a shared file counts once', () async {
    const playlist = 'Disc 1.chd\nDisc 1.chd\nDisc 2.chd\nGame.m3u\n';
    final m3u = write('Game.m3u', text: playlist);
    write('Disc 1.chd', bytes: 3000);

    expect(
      await RomFileSize.of(m3u.path, systemFolder: 'psx'),
      playlist.length + 3000,
    );
  });

  test(
    'a playlist on SAF resolves its discs inside the encoded path',
    () async {
      const folder =
          'content://com.android.externalstorage.documents/tree/primary%3AROMs/'
          'document/primary%3AROMs%2Fpsx%2F';
      const playlist = '.hidden/Game (Disc 1).chd\nGame (Disc 2).chd\n';
      final sizes = {
        '${folder}Game.m3u': playlist.length,
        '$folder.hidden%2FGame%20(Disc%201).chd': 7000,
        '${folder}Game%20(Disc%202).chd': 6000,
      };
      RomFileSize.sizeOf = (path) async => sizes[path] ?? 0;
      RomFileSize.readBytes = (path) async => Uint8List.fromList(
        path.endsWith('.m3u') ? utf8.encode(playlist) : [],
      );

      expect(
        await RomFileSize.of('${folder}Game.m3u', systemFolder: 'psx'),
        playlist.length + 13000,
      );
    },
  );

  test('parseGdiFiles reads names and skips everything else', () {
    expect(
      parseGdiFiles(
        '2\r\n1 0 4 2352 "Track 01.bin" 0\r\n\r\n2 600 0 2352 t2.raw 0\r\njunk\n',
      ),
      ['Track 01.bin', 't2.raw'],
    );
  });

  test('a read that fails shows nothing instead of throwing', () async {
    RomFileSize.isDirectory = (_) async => false;
    RomFileSize.sizeOf = (_) async =>
        throw const FileSystemException('SD card removed');

    expect(
      await RomFileSize.of('/sdcard/Game.gba', systemFolder: 'gba'),
      isNull,
    );
  });
}
