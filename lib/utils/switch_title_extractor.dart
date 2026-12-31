import 'dart:io';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';
import 'package:neostation/services/logger_service.dart';

import '../services/saf_directory_service.dart';

/// Service responsible for extracting Title IDs and metadata from Nintendo Switch ROMs.
///
/// Supports NSP (with or without tickets) and XCI formats by parsing their
/// internal file structures (PFS0, NCA, HEAD) and optionally decrypting headers.
class SwitchTitleExtractor {
  /// Internal storage for cryptographic keys.
  static final Map<String, String> _encryptionKeys = {};

  static final _log = LoggerService.instance;

  /// Tracks if the cryptographic keys have been initialized.
  static bool _keysLoaded = false;

  /// Only the NCA header key is needed for Title ID extraction.
  static const String _prodKeysData = '''
header_key = aeaab1ca08adf9bef12991f369e3c567d6881e4e4a6a47a51f6e4877062d542d
''';

  /// Loads the encryption keys from hardcoded data into the internal map.
  static Future<bool> loadKeys() async {
    if (_keysLoaded) return true;

    try {
      final lines = _prodKeysData.split('\n');
      for (var line in lines) {
        line = line.trim();
        if (line.isEmpty || line.startsWith('#')) continue;

        final parts = line.split('=');
        if (parts.length == 2) {
          _encryptionKeys[parts[0].trim()] = parts[1].trim();
        }
      }
      _keysLoaded = true;
      return true;
    } catch (e) {
      _log.e('Error loading encryption keys: $e');
      return false;
    }
  }

  /// Helper to convert a hexadecimal string to a byte array.
  static Uint8List _hexToBytes(String hex) {
    hex = hex.replaceAll(' ', '');
    final result = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < result.length; i++) {
      result[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return result;
  }

  /// Multiplies the tweak value by alpha in the GF(2^128) field for AES-XTS mode.
  static void _multiplyTweakAlpha(Uint8List tweak) {
    var carry = 0;
    for (var i = 0; i < 16; i++) {
      final b = tweak[i];
      tweak[i] = ((b << 1) | carry) & 0xFF;
      carry = (b >> 7) & 1;
    }
    if (carry != 0) {
      tweak[0] ^= 0x87; // XTS irreducible polynomial.
    }
  }

  /// Decrypts a Nintendo Content Archive (NCA) header using AES-XTS.
  static Uint8List? _decryptNCAHeader(
    Uint8List encryptedHeader,
    String headerKeyHex,
  ) {
    try {
      final keyBytes = _hexToBytes(headerKeyHex);
      if (keyBytes.length != 32) return null;

      // AES-XTS utilizes two distinct 16-byte keys.
      final key1 = keyBytes.sublist(0, 16);
      final key2 = keyBytes.sublist(16, 32);

      final decrypted = Uint8List(0xC00);

      // Decrypt each 0x200-byte sector (6 sectors total).
      for (var sectorNum = 0; sectorNum < 6; sectorNum++) {
        final sectorOffset = sectorNum * 0x200;
        final sectorData = encryptedHeader.sublist(
          sectorOffset,
          sectorOffset + 0x200,
        );

        // Nintendo-specific tweak: big-endian sector number.
        final tweak = Uint8List(16);
        var tempSector = sectorNum;
        for (var i = 15; i >= 0; i--) {
          tweak[i] = tempSector & 0xFF;
          tempSector >>= 8;
        }

        // Encrypt the tweak with key2.
        final cipher2 = AESEngine();
        cipher2.init(true, KeyParameter(key2));
        final encryptedTweak = Uint8List(16);
        cipher2.processBlock(tweak, 0, encryptedTweak, 0);

        final cipher1 = AESEngine();
        cipher1.init(false, KeyParameter(key1));

        for (var i = 0; i < 0x200; i += 16) {
          final block = Uint8List(16);
          for (var j = 0; j < 16; j++) {
            block[j] = sectorData[i + j] ^ encryptedTweak[j];
          }

          final decryptedBlock = Uint8List(16);
          cipher1.processBlock(block, 0, decryptedBlock, 0);

          for (var j = 0; j < 16; j++) {
            decrypted[sectorOffset + i + j] =
                decryptedBlock[j] ^ encryptedTweak[j];
          }

          _multiplyTweakAlpha(encryptedTweak);
        }
      }
      return decrypted;
    } catch (e) {
      return null;
    }
  }

  /// Extracts the Title ID from a decrypted NCA header.
  static String? _extractTitleIdFromNCAHeader(Uint8List decryptedHeader) {
    if (decryptedHeader.length < 0x218) return null;

    // Validate magic identifier (NCA3 = 0x3341434E, NCA2 = 0x3241434E).
    final magic = ByteData.sublistView(
      decryptedHeader,
      0x200,
      0x204,
    ).getUint32(0, Endian.little);
    if (magic != 0x3341434E && magic != 0x3241434E) return null;

    // Title ID is located at offset 0x210 (8 bytes, little-endian).
    final titleId = ByteData.sublistView(
      decryptedHeader,
      0x210,
      0x218,
    ).getUint64(0, Endian.little);

    return titleId.toRadixString(16).toUpperCase().padLeft(16, '0');
  }

  /// Upper bounds for the PFS0 header and `.cnmt.xml` reads. These lengths
  /// come straight from the file, and the Android SAF reader allocates the
  /// whole buffer up front, so a corrupt package with a huge value would run
  /// the app out of memory. Real headers are a few KB.
  @visibleForTesting
  static const int maxPfs0FileCount = 0x1000;
  @visibleForTesting
  static const int maxPfs0StringTableSize = 0x100000;
  @visibleForTesting
  static const int maxCnmtXmlSize = 0x100000;

  /// Extracts game information from a cartridge image (XCI or XCZ) named
  /// [fileName].
  ///
  /// The Title ID comes from the image itself, else from [fileName]. It is
  /// null when neither gives one: the file is still known to be a game.
  static Future<SwitchGameInfo?> _extractFromXCI(
    String path,
    String fileName,
    String displayName,
  ) async {
    final reader = _SwitchByteReader(path);
    if (!await reader.exists()) return null;

    try {
      final magic = await reader.read(0x100, 4);
      if (magic == null || String.fromCharCodes(magic) != 'HEAD') return null;

      String? titleId;
      try {
        titleId = await _titleIdFromCartridge(path);
      } catch (e) {
        _log.w('Could not read the Title ID of $path: $e');
      }
      titleId ??= _gameTitleIdInName(fileName);
      return SwitchGameInfo(titleId, displayName, 'XCI');
    } catch (e) {
      return null;
    } finally {
      await reader.close();
    }
  }

  /// The game Title ID written in [fileName], or null when there is none or it
  /// is an update's or DLC's.
  static String? _gameTitleIdInName(String fileName) {
    final titleId = RegExp(
      r'(?<![0-9a-fA-F])0[14]00[0-9a-fA-F]{12}(?![0-9a-fA-F])',
    ).firstMatch(fileName)?.group(0)?.toUpperCase();
    return isAdditionalContent(titleId) ? null : titleId;
  }

  /// Extracts game information from an NSP/NSZ (Nintendo Submission Package).
  ///
  /// A package can carry more than one title (a base game bundled with its
  /// update or DLC), so every Title ID found is collected and a base
  /// application ID wins over update/DLC IDs. Otherwise a bundle whose base
  /// has no ticket would be classified as its update and dropped from the
  /// library.
  static Future<SwitchGameInfo?> _extractFromNSP(
    String path,
    String displayName,
  ) async {
    final reader = _SwitchByteReader(path);
    if (!await reader.exists()) return null;

    try {
      // Parse Partition Filesystem (PFS0) header.
      final headerBytes = await reader.read(0, 16);
      if (headerBytes == null ||
          headerBytes.length < 16 ||
          String.fromCharCodes(headerBytes.sublist(0, 4)) != 'PFS0') {
        return null;
      }

      final header = ByteData.sublistView(Uint8List.fromList(headerBytes));
      final fileCount = header.getUint32(4, Endian.little);
      final stringTableSize = header.getUint32(8, Endian.little);
      if (fileCount > maxPfs0FileCount ||
          stringTableSize > maxPfs0StringTableSize) {
        _log.w('Skipping $path: implausible PFS0 header size');
        return null;
      }

      const fileEntrySize = 24;
      final fileTableBytes = await reader.read(16, fileCount * fileEntrySize);
      if (fileTableBytes == null ||
          fileTableBytes.length < fileCount * fileEntrySize) {
        return null;
      }

      final stringTableBytes = await reader.read(
        16 + (fileCount * fileEntrySize),
        stringTableSize,
      );
      if (stringTableBytes == null) return null;
      final stringTable = String.fromCharCodes(stringTableBytes);
      final fileTable = ByteData.sublistView(
        Uint8List.fromList(fileTableBytes),
      );
      final dataOffset = 16 + (fileCount * fileEntrySize) + stringTableSize;

      String nameAt(int i) {
        final stringTableOffset = fileTable.getUint32(
          i * fileEntrySize + 16,
          Endian.little,
        );
        final nameEndIndex = stringTable.indexOf('\x00', stringTableOffset);
        return stringTable.substring(
          stringTableOffset,
          nameEndIndex == -1 ? null : nameEndIndex,
        );
      }

      int offsetAt(int i) =>
          fileTable.getUint64(i * fileEntrySize, Endian.little);
      int sizeAt(int i) =>
          fileTable.getUint64(i * fileEntrySize + 8, Endian.little);

      final titleIds = <String>[];
      bool hasBaseId() => titleIds.any((id) => !isAdditionalContent(id));

      // Strategy 1: ticket file names (fastest, covers most packages).
      for (int i = 0; i < fileCount; i++) {
        final internalName = nameAt(i);
        if (internalName.toLowerCase().endsWith('.tik') &&
            internalName.length >= 16) {
          titleIds.add(internalName.substring(0, 16).toUpperCase());
        }
      }

      // Strategy 2: .cnmt.xml metadata, when no ticket named a base game.
      if (!hasBaseId()) {
        for (int i = 0; i < fileCount && !hasBaseId(); i++) {
          if (!nameAt(i).toLowerCase().endsWith('.cnmt.xml')) continue;
          final fileSize = sizeAt(i);
          if (fileSize <= 0 || fileSize > maxCnmtXmlSize) continue;
          final xmlBytes = await reader.read(
            dataOffset + offsetAt(i),
            fileSize,
          );
          if (xmlBytes == null) continue;
          final xmlContent = utf8.decode(xmlBytes, allowMalformed: true);
          final match = RegExp(r'<(TitleId|Id)>0x([0-9a-fA-F]+)</\1>')
              .firstMatch(xmlContent);
          if (match != null) titleIds.add(match.group(2)!.toUpperCase());
        }
      }

      // Strategy 3: decrypt .cnmt.nca headers as a last resort.
      if (!hasBaseId() &&
          _keysLoaded &&
          _encryptionKeys.containsKey('header_key')) {
        for (int i = 0; i < fileCount && !hasBaseId(); i++) {
          if (!nameAt(i).toLowerCase().endsWith('.cnmt.nca')) continue;
          final encryptedHeader = await reader.read(
            dataOffset + offsetAt(i),
            0xC00,
          );
          if (encryptedHeader == null || encryptedHeader.length < 0xC00) {
            continue;
          }
          final decryptedHeader = _decryptNCAHeader(
            Uint8List.fromList(encryptedHeader),
            _encryptionKeys['header_key']!,
          );
          if (decryptedHeader == null) continue;
          final titleId = _extractTitleIdFromNCAHeader(decryptedHeader);
          if (titleId != null) titleIds.add(titleId);
        }
      }

      if (titleIds.isEmpty) return null;
      final titleId = titleIds.firstWhere(
        (id) => !isAdditionalContent(id),
        orElse: () => titleIds.first,
      );
      return SwitchGameInfo(titleId, displayName, 'NSP');
    } catch (e) {
      return null;
    } finally {
      await reader.close();
    }
  }

  /// Whether [titleId] is a standalone update or DLC rather than a game.
  ///
  /// Application IDs have their low 13 bits clear. An update is the base ID
  /// + 0x800 and DLC is base + 0x1000 + n (n >= 1), so both have a non-zero
  /// low 12 bits while a base game never does. Malformed or non-application
  /// IDs return false so unknown files stay visible.
  static bool isAdditionalContent(String? titleId) {
    if (titleId == null ||
        !RegExp(r'^0100[0-9a-fA-F]{12}$').hasMatch(titleId)) {
      return false;
    }
    return int.parse(titleId.substring(13), radix: 16) != 0;
  }

  /// The name shown for an unscraped game: the file name without its
  /// extension.
  @visibleForTesting
  static String displayNameFor(String filePath) =>
      p.basenameWithoutExtension(_fileNameFor(filePath));

  /// The file name (with extension) of a plain path or a SAF `content://`
  /// URI. SAF URIs carry the path URL-encoded
  /// (`primary%3AROMs%2Fswitch%2FGame.nsz`), so they are decoded first.
  static String _fileNameFor(String filePath) {
    if (!filePath.startsWith('content://')) return p.basename(filePath);
    var name = filePath;
    try {
      name = Uri.decodeComponent(filePath);
    } catch (_) {
      // Keep the raw URI if it is not valid percent-encoding.
    }
    // A SAF document id can keep a volume prefix ("primary:Game.nsp").
    return name.split('/').last.split(':').last;
  }

  /// Title ID to launch the game at [path] by, or null when it cannot be told.
  ///
  /// Meant for apps that start an installed game by its Title ID instead of
  /// by its file. Package metadata wins over a Title ID in the file name, and
  /// a standalone update or DLC gives null, since neither is a game to start.
  /// [fileName] is derived from [path] when omitted.
  static Future<String?> launchTitleId(String path, {String? fileName}) async {
    await loadKeys();
    final name = fileName ?? _fileNameFor(path);
    String? titleId;
    try {
      switch (p.extension(name).toLowerCase()) {
        case '.nsp' || '.nsz':
          titleId = (await _extractFromNSP(path, name))?.titleId;
        case '.xci' || '.xcz':
          titleId = await _titleIdFromCartridge(path);
        default:
          return null;
      }
    } catch (e) {
      _log.w('Could not read the Title ID of $path: $e');
    }
    titleId ??= _gameTitleIdInName(name);
    if (titleId == null || isAdditionalContent(titleId)) return null;
    return titleId.toUpperCase();
  }

  /// Reads the application Title ID out of a cartridge image (XCI or XCZ).
  ///
  /// The cartridge header itself holds no Title ID. The games are in the
  /// image's `secure` partition, whose `.cnmt.nca` files name their title in
  /// their encrypted header.
  static Future<String?> _titleIdFromCartridge(String path) async {
    final header = _encryptionKeys['header_key'];
    if (header == null) return null;
    final reader = _SwitchByteReader(path);
    if (!await reader.exists()) return null;
    try {
      final start = await reader.read(0x100, 0x40);
      if (start == null ||
          start.length < 0x40 ||
          String.fromCharCodes(start.sublist(0, 4)) != 'HEAD') {
        return null;
      }
      final rootOffset = ByteData.sublistView(Uint8List.fromList(start))
          .getUint64(0x30, Endian.little);

      final root = await _readHfs0(reader, rootOffset);
      final secureOffset = root?['secure'];
      if (secureOffset == null) return null;
      final secure = await _readHfs0(reader, secureOffset);
      if (secure == null) return null;

      for (final file in secure.entries) {
        if (!file.key.toLowerCase().endsWith('.cnmt.nca')) continue;
        final encrypted = await reader.read(file.value, 0xC00);
        if (encrypted == null || encrypted.length < 0xC00) continue;
        final decrypted = _decryptNCAHeader(
          Uint8List.fromList(encrypted),
          header,
        );
        if (decrypted == null) continue;
        final titleId = _extractTitleIdFromNCAHeader(decrypted);
        // A cartridge can carry its game's update or DLC beside the game.
        if (titleId != null && !isAdditionalContent(titleId)) return titleId;
      }
      return null;
    } finally {
      await reader.close();
    }
  }

  /// File names and absolute offsets of the HFS0 partition at [offset], or
  /// null when there is none.
  static Future<Map<String, int>?> _readHfs0(
    _SwitchByteReader reader,
    int offset,
  ) async {
    const entrySize = 0x40;
    if (offset <= 0) return null;
    final header = await reader.read(offset, 16);
    if (header == null ||
        header.length < 16 ||
        String.fromCharCodes(header.sublist(0, 4)) != 'HFS0') {
      return null;
    }
    final view = ByteData.sublistView(Uint8List.fromList(header));
    final fileCount = view.getUint32(4, Endian.little);
    final namesSize = view.getUint32(8, Endian.little);
    if (fileCount > maxPfs0FileCount || namesSize > maxPfs0StringTableSize) {
      return null;
    }

    final tableSize = fileCount * entrySize;
    final table = await reader.read(offset + 16, tableSize + namesSize);
    if (table == null || table.length < tableSize + namesSize) return null;
    final entries = ByteData.sublistView(Uint8List.fromList(table));
    final names = String.fromCharCodes(table.sublist(tableSize));
    final dataOffset = offset + 16 + tableSize + namesSize;

    final files = <String, int>{};
    for (var i = 0; i < fileCount; i++) {
      final entry = i * entrySize;
      final nameStart = entries.getUint32(entry + 16, Endian.little);
      if (nameStart >= names.length) continue;
      final nameEnd = names.indexOf('\x00', nameStart);
      files[names.substring(nameStart, nameEnd == -1 ? null : nameEnd)] =
          dataOffset + entries.getUint64(entry, Endian.little);
    }
    return files;
  }

  /// Main entry point to extract Title ID and metadata from a Switch ROM
  /// (NSP, NSZ, XCI or XCZ). [fileName] is the scanned entry's own name, used
  /// for the extension and the display name; it is derived from [path] when
  /// omitted.
  static Future<SwitchGameInfo?> extractGameInfo(
    String path, {
    String? fileName,
  }) async {
    if (!_keysLoaded) await loadKeys();

    final name = fileName ?? _fileNameFor(path);
    final displayName = p.basenameWithoutExtension(name);
    final extension = p.extension(name).toLowerCase();
    if (extension == '.nsp' || extension == '.nsz') {
      return await _extractFromNSP(path, displayName);
    } else if (extension == '.xci' || extension == '.xcz') {
      return await _extractFromXCI(path, name, displayName);
    }
    return null;
  }
}

/// Container for metadata extracted from a Nintendo Switch game file.
class SwitchGameInfo {
  /// Null for a cartridge image whose ID could not be read.
  final String? titleId;
  final String gameName;
  final String format; // 'NSP' or 'XCI'

  SwitchGameInfo(this.titleId, this.gameName, this.format);

  @override
  String toString() => '$titleId | $format | $gameName';
}

/// Internal helper for reading byte ranges from standard files or Android SAF URIs.
class _SwitchByteReader {
  final String path;
  RandomAccessFile? _raf;
  final bool isSaf;

  _SwitchByteReader(this.path) : isSaf = path.startsWith('content://');

  Future<bool> exists() async {
    if (isSaf) return true;
    return await File(path).exists();
  }

  Future<Uint8List?> read(int offset, int length) async {
    if (isSaf) {
      return await SafDirectoryService.readRange(path, offset, length);
    } else {
      _raf ??= await File(path).open();
      await _raf!.setPosition(offset);
      return await _raf!.read(length);
    }
  }

  Future<void> close() async {
    if (_raf != null) {
      await _raf!.close();
      _raf = null;
    }
  }
}
