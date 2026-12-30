import 'dart:typed_data';

import 'package:pointycastle/export.dart';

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

/// A cartridge image holding one `.cnmt.nca` per entry of [titleIds].
Uint8List buildXci(List<String> titleIds) {
  const rootOffset = 0xF000;
  final start = Uint8List(rootOffset);
  start.setRange(0x100, 0x104, 'HEAD'.codeUnits);
  // Not a Title ID: the size, in pages, that sits at 0x118 in a real header.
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
