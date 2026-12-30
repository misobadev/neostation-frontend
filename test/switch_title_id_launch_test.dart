import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:neostation/models/game_model.dart';
import 'package:neostation/services/launcher_service.dart';
import 'package:neostation/utils/switch_title_extractor.dart';
import 'package:pointycastle/export.dart';

/// Peanuts Native and Asterwake play an `.nsp` or `.xci` as an entry of their
/// own library, found by Title ID, so the launch has to read the ID from the
/// file. A `.nup` or `.nutshell` still opens by path.
const _baseId = '01007EF00011E000';
const _updateId = '01007EF00011E800';

/// The public NCA header key, as in `SwitchTitleExtractor`.
const _headerKey =
    'aeaab1ca08adf9bef12991f369e3c567d6881e4e4a6a47a51f6e4877062d542d';

Uint8List _key(int start) => Uint8List.fromList([
  for (var i = start; i < start + 16; i++)
    int.parse(_headerKey.substring(i * 2, i * 2 + 2), radix: 16),
]);

/// An encrypted NCA header (AES-XTS, 0x200-byte sectors) naming [titleId].
Uint8List _ncaHeader(String titleId) {
  final plain = Uint8List(0xC00);
  plain.setRange(0x200, 0x204, 'NCA3'.codeUnits);
  for (var i = 0; i < 8; i++) {
    plain[0x210 + i] = int.parse(
      titleId.substring(14 - i * 2, 16 - i * 2),
      radix: 16,
    );
  }
  final data = AESEngine()..init(true, KeyParameter(_key(0)));
  final tweaks = AESEngine()..init(true, KeyParameter(_key(16)));
  final out = Uint8List(plain.length);
  for (var sector = 0; sector < 6; sector++) {
    final number = Uint8List(16)..[15] = sector;
    final tweak = Uint8List(16);
    tweaks.processBlock(number, 0, tweak, 0);
    for (var at = sector * 0x200; at < (sector + 1) * 0x200; at += 16) {
      final block = Uint8List.fromList([
        for (var i = 0; i < 16; i++) plain[at + i] ^ tweak[i],
      ]);
      final done = Uint8List(16);
      data.processBlock(block, 0, done, 0);
      for (var i = 0; i < 16; i++) {
        out[at + i] = done[i] ^ tweak[i];
      }
      var carry = 0;
      for (var i = 0; i < 16; i++) {
        final next = tweak[i] >> 7;
        tweak[i] = ((tweak[i] << 1) | carry) & 0xFF;
        carry = next;
      }
      if (carry != 0) tweak[0] ^= 0x87;
    }
  }
  return out;
}

Uint8List _hfs0(Map<String, Uint8List> files) {
  final names = <int>[];
  final data = <int>[];
  final table = ByteData(files.length * 0x40);
  var i = 0;
  for (final MapEntry(key: name, value: bytes) in files.entries) {
    table.setUint64(i * 0x40, data.length, Endian.little);
    table.setUint64(i * 0x40 + 8, bytes.length, Endian.little);
    table.setUint32(i * 0x40 + 16, names.length, Endian.little);
    names.addAll('$name\x00'.codeUnits);
    data.addAll(bytes);
    i++;
  }
  final header = ByteData(16)
    ..setUint32(4, files.length, Endian.little)
    ..setUint32(8, names.length, Endian.little);
  final head = header.buffer.asUint8List()..setRange(0, 4, 'HFS0'.codeUnits);
  return Uint8List.fromList([
    ...head,
    ...table.buffer.asUint8List(),
    ...names,
    ...data,
  ]);
}

Uint8List _xci(List<String> titleIds) {
  const rootOffset = 0xF000;
  final start = Uint8List(rootOffset);
  start.setRange(0x100, 0x104, 'HEAD'.codeUnits);
  // Not a Title ID: the page count that sits at 0x118 in a real header.
  start.setRange(0x118, 0x120, [1, 2, 3, 4, 0, 0, 0, 0]);
  ByteData.sublistView(start).setUint64(0x130, rootOffset, Endian.little);
  final secure = _hfs0({
    'program.nca': Uint8List(64),
    for (final (i, id) in titleIds.indexed) 'meta$i.cnmt.nca': _ncaHeader(id),
  });
  return Uint8List.fromList([
    ...start,
    ..._hfs0({'normal': Uint8List(32), 'secure': secure}),
  ]);
}

void main() {
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('switch_title_id'));
  tearDown(() => root.deleteSync(recursive: true));

  String write(String name, List<int> bytes) =>
      (File('${root.path}/$name')..writeAsBytesSync(bytes)).path;

  group('SwitchTitleExtractor.launchTitleId', () {
    for (final extension in ['xci', 'xcz']) {
      test('reads the game from a cartridge image (.$extension)', () async {
        final path = write('Game.$extension', _xci([_updateId, _baseId]));
        expect(await SwitchTitleExtractor.launchTitleId(path), _baseId);
      });
    }

    test('falls back to the Title ID in the file name', () async {
      final path = write('Game [$_baseId][v0].nsp', [1, 2, 3]);
      expect(await SwitchTitleExtractor.launchTitleId(path), _baseId);
    });

    test('gives nothing for an update, a .nup or an unreadable file', () async {
      for (final name in [
        'Game [$_updateId].nsp',
        'Game [$_baseId].nup',
        'Game.xci',
      ]) {
        final path = write(name, [1, 2, 3]);
        expect(
          await SwitchTitleExtractor.launchTitleId(path),
          isNull,
          reason: name,
        );
      }
    });
  });

  group('resolveAndroidLaunchFiles', () {
    Future<Map<String, String>> extrasFor(String path) async {
      final command = <String, dynamic>{
        'extras': [
          {'key': 'title_id', 'value': '{file.switch_title_id}'},
          {'key': 'game', 'value': path},
        ],
      };
      await LauncherService.instance.resolveAndroidLaunchFiles(
        command,
        GameModel(
          romname: 'Game',
          realname: 'Game',
          name: 'Game',
          year: '',
          developer: '',
          publisher: '',
          genre: '',
          players: '1',
          rating: 0,
          romPath: path,
        ),
      );
      return {
        for (final extra in command['extras'] as List)
          extra['key'] as String: extra['value'] as String,
      };
    }

    test('sends the Title ID of an .xci', () async {
      final path = write('Game.xci', _xci([_baseId]));
      expect(await extrasFor(path), {'title_id': _baseId, 'game': path});
    });

    test('sends only the path of a .nup', () async {
      final path = write('Game [$_baseId].nup', [1]);
      expect(await extrasFor(path), {'game': path});
    });
  });
}
