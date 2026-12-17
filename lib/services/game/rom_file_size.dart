import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../constants/system_folder_names.dart';
import '../../utils/disc/cue_sheet.dart';
import '../../utils/disc/disc_paths.dart';
import '../../utils/disc/gdi_sheet.dart';
import '../../utils/disc/m3u_playlist.dart';
import '../../utils/optimized_md5_utils.dart';
import '../logger_service.dart';

/// The size on disk of a game's ROM, for the details card.
///
/// This is the files themselves, as the user's storage holds them: a zip counts
/// at its compressed size. It is not `user_roms.rom_size`, which the scraper
/// fills with the size of the ROM *inside* an archive and only for games it has
/// fingerprinted.
///
/// A game launched through a descriptor — an `.m3u` playlist, a `.cue` sheet
/// or a `.gdi` — counts the descriptor plus every file it names, so a
/// multi-disc game shows the size of its discs rather than of a few lines of
/// text.
class RomFileSize {
  RomFileSize._();

  static final _log = LoggerService.instance;

  /// Reads a path's size in bytes. Swapped out by tests.
  @visibleForTesting
  static Future<int> Function(String path) sizeOf =
      OptimizedMd5Utils.getFileSize;

  /// Tells a desktop folder from a file. Swapped out by tests.
  @visibleForTesting
  static Future<bool> Function(String path) isDirectory =
      FileSystemEntity.isDirectory;

  /// Reads a descriptor's contents. Swapped out by tests.
  @visibleForTesting
  static Future<Uint8List> Function(String path) readBytes =
      OptimizedMd5Utils.readAllBytes;

  /// Restores the real file access after a test.
  @visibleForTesting
  static void resetForTesting() {
    sizeOf = OptimizedMd5Utils.getFileSize;
    isDirectory = FileSystemEntity.isDirectory;
    readBytes = OptimizedMd5Utils.readAllBytes;
  }

  /// Descriptors bigger than this are not read as text: a real one is a few
  /// hundred bytes, and a mislabelled disc image must not be pulled into
  /// memory to find out.
  static const int _maxDescriptorBytes = 256 * 1024;

  /// The size in bytes of the ROM at [romPath], or null when there is no
  /// size worth showing.
  ///
  /// Null for:
  /// - an installed Android app ([systemFolder] `android` or `android_games`),
  ///   whose path is a package name
  /// - a folder (a PS3 game, a `.app` bundle), which has no single size
  /// - a path that can't be read, such as a removed SD card or a URL
  /// - an empty file, or a SAF document that reports no size
  ///
  /// On Android a `content://` path is sized through the document provider,
  /// on desktop through the file system. A file a descriptor names but that
  /// isn't there is left out of the total rather than failing it.
  static Future<int?> of(String? romPath, {String? systemFolder}) async {
    if (romPath == null || romPath.isEmpty) return null;
    if (SystemFolderNames.isAndroidApps(systemFolder)) return null;
    try {
      if (!romPath.startsWith('content://') && await isDirectory(romPath)) {
        return null;
      }
      final bytes = await _total(romPath, <String>{}, depth: 0);
      return bytes > 0 ? bytes : null;
    } catch (e) {
      _log.w('Could not read the size of $romPath: $e');
      return null;
    }
  }

  /// [path]'s own size plus, for a descriptor, the files it names. [counted]
  /// keeps a file shared by two entries (or a playlist naming itself) from
  /// being added twice; [depth] lets an `.m3u` reach a disc's `.cue` tracks
  /// and stops there.
  static Future<int> _total(
    String path,
    Set<String> counted, {
    required int depth,
  }) async {
    if (!counted.add(path)) return 0;
    final own = await _sizeOrZero(path);
    if (depth > 1 || own <= 0 || own > _maxDescriptorBytes) return own;

    final references = await _referencedFiles(path);
    var total = own;
    for (final reference in references) {
      final sibling = resolveDiscSibling(path, reference);
      if (sibling.isEmpty) continue;
      total += await _total(sibling, counted, depth: depth + 1);
    }
    return total;
  }

  /// The files a descriptor at [path] names, as written in it. Empty for any
  /// other file.
  static Future<List<String>> _referencedFiles(String path) async {
    final lower = path.toLowerCase();
    final List<String> Function(String text)? parse;
    if (lower.endsWith('.m3u') || lower.endsWith('.m3u8')) {
      parse = parseM3uEntries;
    } else if (lower.endsWith('.cue')) {
      parse = (text) => CueSheet.parse(text).files;
    } else if (lower.endsWith('.gdi')) {
      parse = parseGdiFiles;
    } else {
      parse = null;
    }
    if (parse == null) return const [];

    try {
      final bytes = await readBytes(path);
      if (bytes.isEmpty) return const [];
      String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        // latin1 decodes any byte, and file names in old sheets often are.
        text = latin1.decode(bytes);
      }
      return parse(text.replaceAll('\r', ''));
    } catch (e) {
      _log.w('Could not read $path to size the files it names: $e');
      return const [];
    }
  }

  static Future<int> _sizeOrZero(String path) async {
    try {
      return await sizeOf(path);
    } catch (_) {
      return 0;
    }
  }
}
